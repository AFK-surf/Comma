defmodule SalixIM.GroupTriage.LarkSuite do
  @moduledoc """
  The Feishu and Lark adapter of group triage (`SalixIM.GroupTriage.Adapter`).

  * `observe_ambient/4` is called by `SalixIM.ProviderHTTP` (Feishu) and
    `SalixIM.LarkInbound` (Lark) for a verified group message that is not for
    the Router: no mention of the bot, not a thread the bot joined, not a
    thread bound to a Task. It only stores the message in its batch; it never
    changes the webhook answer.
  * Senders are named from the directory; recent context is the thread's or
    the chat's history.
  * Before a reaction or reply, the thread's (or the chat's) newest page is
    read again (`current?/3`): the newest message must still be there,
    neither deleted nor edited, with no person or bot writing after it.
  * A reply goes in the newest message's thread. An escalation is a private,
    read-only investigation Task (`:task_thread`, `TaskDelegator`): nothing is
    written to the chat when it starts.
  """

  @behaviour SalixIM.GroupTriage.Adapter

  require Logger

  import SalixIM.GroupTriage, only: [text: 1, bounded: 2]

  alias SalixIM.{
    FeishuThreadTaskBinding,
    GroupTriage,
    LarkThreads,
    LarkThreadTaskBinding,
    ProviderConnects,
    ProviderObservations
  }

  alias SalixIM.Provider.{Feishu, Lark}
  alias SalixStore.GroupTriage, as: Store

  @max_context_messages 10
  @max_context_text_bytes 500
  @max_interactive_text_bytes 2_000
  @chat_page_size 100
  @max_chat_pages 3
  @chat_id ~r/\Aoc_[A-Za-z0-9_-]{1,125}\z/

  @standard_emojis SalixIM.Provider.LarkSuite.Emojis.standard()
  @sample_ttl_ms :timer.minutes(10)
  @max_sample_messages 3
  @max_observed_reactions 32
  @guidance "Use reactions for lightweight acknowledgement. Pick the emoji that fits this message's content and tone rather than reusing one default. Prefer a fitting org custom emoji from custom_emojis when its name or observed use makes the meaning clear; never invent emoji_type values outside allowed_emojis."

  @impl true
  def capabilities, do: %{thread_escalation: :task_thread}

  ## Intake

  @doc """
  Stores one ambient group message for triage when its chat is watched.
  Best effort: always `:ok`, whatever the message or the store does.
  """
  @spec observe_ambient(String.t(), map(), map(), map()) :: :ok
  def observe_ambient(provider, connect, message, sender)
      when provider in ["feishu", "lark"] and is_map(connect) and is_map(message) and
             is_map(sender) do
    chat_id = text(message["chat_id"])
    thread_id = text(message["thread_id"])

    # Without the bot's own ID a mention of the bot cannot be told apart from
    # ambient talk, so such a connect's messages are never triaged.
    with true <- connect["owner_only"] != true,
         true <- text(connect["bot_open_id"]) != "",
         true <- text(message["chat_type"]) == "group",
         true <- text(sender["sender_type"]) == "user",
         tenant_id when tenant_id != "" <- text(connect["tenant_id"]),
         connect_id when connect_id != "" <- text(connect["connect_id"]),
         message_id when message_id != "" <- text(message["message_id"]),
         true <- chat_id != "",
         true <- not bound_thread?(provider, connect, chat_id, thread_id),
         true <-
           not left_thread?(provider, connect, chat_id, thread_id, text(message["root_id"])) do
      {sent_at_ms, sent_at_verified} = sent_at(message)
      {display_text, query_text} = message_texts(message)

      ambient =
        %{
          message_id: message_id,
          sender_id: text(get_in(sender, ["sender_id", "open_id"])),
          sender_name: "",
          text: display_text,
          sent_at_ms: sent_at_ms,
          sent_at_verified: sent_at_verified
        }
        |> then(&if(is_binary(query_text), do: Map.put(&1, :query_text, query_text), else: &1))

      GroupTriage.store_ambient(provider, tenant_id, connect_id, chat_id, thread_id, ambient)
    else
      _not_watched -> :ok
    end
  rescue
    exception ->
      Logger.warning("group_triage_observe_failed #{inspect(exception.__struct__)}")
      :ok
  catch
    _kind, _reason -> :ok
  end

  def observe_ambient(_provider, _connect, _message, _sender), do: :ok

  @doc """
  Records a Feishu or Lark `im.message.reaction.created_v1` event's `emoji_type`
  into the connect's bounded observed emoji catalog so group triage can reuse
  the organization's custom emojis. Ignores the bot's own reactions. Best
  effort: always `:ok`.
  """
  @spec observe_reaction(String.t(), map(), map()) :: :ok
  def observe_reaction(provider, connect, envelope)
      when provider in ["feishu", "lark"] and is_map(connect) and is_map(envelope) do
    event = if is_map(envelope["event"]), do: envelope["event"], else: %{}
    reaction_type = if is_map(event["reaction_type"]), do: event["reaction_type"], else: %{}
    user_id = if is_map(event["user_id"]), do: event["user_id"], else: %{}
    emoji_type = text(reaction_type["emoji_type"])
    operator_type = text(event["operator_type"])
    actor_open_id = text(user_id["open_id"])
    bot_open_id = text(connect["bot_open_id"])
    connect_id = text(connect["connect_id"])

    bot_reaction? =
      operator_type == "app" or (bot_open_id != "" and actor_open_id == bot_open_id)

    if connect_id != "" and emoji_type != "" and not bot_reaction? do
      _ = ProviderObservations.record_lark_suite_emoji(provider, connect_id, emoji_type)
    end

    :ok
  rescue
    exception ->
      Logger.warning("group_triage_observe_reaction_failed #{inspect(exception.__struct__)}")
      :ok
  catch
    _kind, _reason -> :ok
  end

  def observe_reaction(_provider, _connect, _envelope), do: :ok

  defp bound_thread?(_provider, _connect, _chat_id, ""), do: false

  defp bound_thread?("feishu", connect, chat_id, thread_id),
    do: FeishuThreadTaskBinding.active_binding(connect, chat_id, thread_id) != :none

  defp bound_thread?("lark", connect, chat_id, thread_id),
    do: LarkThreadTaskBinding.active_binding(connect, chat_id, thread_id) != :none

  defp left_thread?(provider, connect, chat_id, "", root_id),
    do:
      (root_id != "" and thread_status(provider, connect, chat_id, root_id) == :left) or
        thread_status(provider, connect, chat_id, chat_id) == :left

  defp left_thread?(provider, connect, chat_id, thread_id, root_id) do
    case thread_status(provider, connect, chat_id, thread_id) do
      :left -> true
      s when s in [:joined, :participating] -> false
      :none -> root_id != "" and thread_status(provider, connect, chat_id, root_id) == :left
    end
  end

  defp left_target?(batch, connect, target) do
    thread_id = if (t = text(target["thread_id"])) != "", do: t, else: text(batch.thread_key)
    left_thread?(batch.provider, connect, batch.chat_id, thread_id, text(target["root_id"]))
  end

  defp thread_status("feishu", connect, chat_id, id),
    do: ProviderConnects.feishu_thread_participation_status(connect, chat_id, id)

  defp thread_status("lark", connect, chat_id, id),
    do: LarkThreads.status(connect, chat_id, id)

  @doc false
  # The readable text of a Feishu or Lark message: text and rich-text (post)
  # content, mention keys replaced by the mentioned names; any other message
  # type is named by its type.
  def message_text(message) do
    {display_text, _query_text} = message_texts(message)
    display_text
  end

  defp message_texts(message) do
    mentions =
      for mention <- List.wrap(message["mentions"]),
          is_map(mention),
          key = text(mention["key"]),
          key != "",
          do: {key, "@" <> text(mention["name"])}

    content =
      case Jason.decode(text(message["content"])) do
        {:ok, %{} = content} -> content
        _invalid -> %{}
      end

    {raw_body, synthetic?} =
      case text(message["message_type"] || message["msg_type"]) do
        "text" -> {text(content["text"]), false}
        "post" -> {post_text(content), false}
        "interactive" -> {interactive_text(content), false}
        "" -> {text(content["text"]), false}
        type -> {"[#{type}]", true}
      end

    display =
      Enum.reduce(mentions, raw_body, fn {key, name}, acc -> String.replace(acc, key, name) end)

    {display, if(synthetic?, do: "", else: nil)}
  end

  defp interactive_text(content) when is_map(content) do
    title =
      case content do
        %{"header" => %{"title" => title_node}} -> collect_card_text(title_node)
        %{"title" => t} when is_binary(t) -> [String.trim(t)]
        _ -> []
      end

    body =
      content
      |> Map.drop(["header", "title"])
      |> collect_card_text()

    text =
      (title ++ body)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")
      |> bounded(@max_interactive_text_bytes)

    if text == "", do: "[interactive]", else: text
  end

  defp collect_card_text(%{"tag" => tag, "content" => value})
       when tag in ["markdown", "lark_md", "plain_text"] and is_binary(value),
       do: [value]

  defp collect_card_text(%{"tag" => tag, "text" => value})
       when tag in ["text", "a", "markdown", "lark_md", "plain_text"] and is_binary(value),
       do: [value]

  defp collect_card_text(%{"tag" => "at", "user_name" => name}) when is_binary(name),
    do: ["@" <> name]

  defp collect_card_text(%{"tag" => "div"} = node) do
    collect_card_text(node["text"]) ++ collect_card_text(node["fields"])
  end

  defp collect_card_text(%{} = node) do
    Enum.flat_map(
      ~w(title header body elements fields columns text content),
      fn key ->
        case Map.get(node, key) do
          value when is_binary(value) and key == "content" -> [value]
          value when is_map(value) or is_list(value) -> collect_card_text(value)
          _ -> []
        end
      end
    )
  end

  defp collect_card_text(list) when is_list(list),
    do: Enum.flat_map(list, &collect_card_text/1)

  defp collect_card_text(_other), do: []

  defp post_text(content) do
    post =
      case content do
        %{"content" => _} -> content
        other -> other |> Map.values() |> Enum.find(%{}, &is_map/1)
      end

    title = text(post["title"])

    lines =
      for line <- List.wrap(post["content"]), is_list(line) do
        Enum.map_join(line, "", fn
          %{"tag" => "text", "text" => value} -> to_string(value)
          %{"tag" => "a", "text" => value} -> to_string(value)
          %{"tag" => "at", "user_name" => name} -> "@" <> to_string(name)
          %{"tag" => "code_block", "text" => value} -> to_string(value)
          _other -> ""
        end)
      end

    [title | lines] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
  end

  defp sent_at(message) do
    case Integer.parse(text(message["create_time"])) do
      {ms, ""} when ms > 0 -> {ms, true}
      _missing -> {SystemsClock.system_time(:millisecond), false}
    end
  end

  # The evaluator, the timeline and the audited reveal show who wrote each
  # message. At most one directory read per distinct sender of the batch.
  @impl true
  def sender_names(batch, connect, opts) do
    names =
      batch.messages_json
      |> Enum.map(& &1["sender_id"])
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()
      |> Map.new(fn open_id -> {open_id, user_name(batch, connect, open_id, opts)} end)

    messages =
      Enum.map(batch.messages_json, fn message ->
        case names[message["sender_id"]] do
          name when is_binary(name) and name != "" -> Map.put(message, "sender_name", name)
          _unknown -> message
        end
      end)

    %{batch | messages_json: messages}
  end

  defp user_name(batch, connect, open_id, opts) do
    case call(batch, connect, "get_user", %{"user_id" => open_id}, opts) do
      {:ok, %{"user" => %{} = user}} -> text(user["name"])
      _unreadable -> ""
    end
  end

  @impl true
  def recent_context(batch, connect, opts) do
    raw_messages = fetch_recent_messages(batch, connect, opts)
    batch_ids = MapSet.new(List.wrap(batch.message_ids))

    earliest_ms =
      batch.messages_json
      |> Enum.map(& &1["sent_at_ms"])
      |> Enum.filter(&(is_integer(&1) and &1 > 0))
      |> Enum.min(fn -> 0 end)

    # The page lists the newest first; oldest first, the sort keeps messages
    # of one millisecond in the order they were written.
    raw_messages
    |> Enum.reverse()
    |> Enum.filter(&is_map/1)
    |> Enum.reject(&(&1["deleted"] == true))
    |> Enum.map(&normalize_context_message(&1, connect))
    |> Enum.reject(fn msg ->
      msg["message_id"] == "" or
        MapSet.member?(batch_ids, msg["message_id"]) or
        msg["text"] == "" or
        (earliest_ms > 0 and msg["sent_at_ms"] > earliest_ms)
    end)
    |> Enum.sort_by(&Store.message_order(batch.provider, &1))
    |> Enum.take(-@max_context_messages)
  rescue
    _exception -> []
  catch
    _kind, _reason -> []
  end

  defp fetch_recent_messages(batch, connect, opts) do
    page_params = %{"page_size" => 20, "sort_type" => "ByCreateTimeDesc"}

    if batch.thread_key != "" do
      case call(
             batch,
             connect,
             "get_thread_replies",
             Map.put(page_params, "thread_id", batch.thread_key),
             opts
           ) do
        {:ok, %{"messages" => msgs}} when is_list(msgs) and msgs != [] ->
          msgs

        _fallback ->
          fetch_chat_history(batch, connect, page_params, opts)
      end
    else
      fetch_chat_history(batch, connect, page_params, opts)
    end
  end

  defp fetch_chat_history(batch, connect, page_params, opts) do
    case call(
           batch,
           connect,
           "get_chat_history",
           Map.put(page_params, "chat_id", batch.chat_id),
           opts
         ) do
      {:ok, %{"messages" => msgs}} when is_list(msgs) -> msgs
      _unreadable -> []
    end
  end

  defp normalize_context_message(msg, connect) do
    sent_at_ms =
      cond do
        is_integer(msg["sent_at_ms"]) and msg["sent_at_ms"] > 0 ->
          msg["sent_at_ms"]

        true ->
          case Integer.parse(text(msg["create_time"])) do
            {ms, ""} when ms > 0 -> ms
            _ -> 0
          end
      end

    sender_name =
      case text(msg["sender_name"]) do
        "" -> text(get_in(msg, ["sender", "name"]))
        name -> name
      end

    raw_text =
      case text(msg["text"]) do
        "" -> ""
        value -> value |> Store.redact() |> bounded(@max_context_text_bytes)
      end

    %{
      "message_id" => text(msg["message_id"]),
      "sender_name" => sender_name,
      "speaker_role" => context_speaker_role(msg, connect),
      "text" => raw_text,
      "sent_at_ms" => sent_at_ms
    }
  end

  defp context_speaker_role(msg, connect) do
    bot_open_id = text(connect["bot_open_id"])
    app_id = text(connect["app_id"])

    sender_id =
      case text(msg["sender_id"]) do
        "" -> text(get_in(msg, ["sender", "id"]))
        id -> id
      end

    sender_type =
      case text(msg["sender_type"]) do
        "" -> text(get_in(msg, ["sender", "sender_type"]))
        kind -> kind
      end

    cond do
      (bot_open_id != "" and sender_id == bot_open_id) or
          (app_id != "" and sender_id == app_id) ->
        "self_bot"

      sender_type in ["app", "bot"] ->
        "other_bot"

      true ->
        "human"
    end
  end

  @doc false
  def standard_emojis, do: @standard_emojis

  @impl true
  def expression_context(batch, connect, recent_context, opts) do
    record = load_observed_emojis(batch, connect, recent_context, opts)
    observed_map = if is_map(record["emojis"]), do: record["emojis"], else: %{}
    standard_down = MapSet.new(@standard_emojis, &String.downcase/1)

    custom_emojis =
      observed_map
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(standard_down, String.downcase(&1)))
      |> Enum.sort()

    allowed_emojis = @standard_emojis ++ custom_emojis
    allowed_set = MapSet.new(allowed_emojis)

    observed_reactions =
      observed_map
      |> Enum.flat_map(fn
        {emoji, %{"count" => count}}
        when is_binary(emoji) and is_integer(count) and count > 0 ->
          if MapSet.member?(allowed_set, emoji),
            do: [%{"emoji" => emoji, "count" => count}],
            else: []

        _ ->
          []
      end)
      |> Enum.sort_by(fn %{"emoji" => emoji, "count" => count} -> {-count, emoji} end)
      |> Enum.take(@max_observed_reactions)

    %{
      "standard_emojis" => @standard_emojis,
      "custom_emojis" => custom_emojis,
      "allowed_emojis" => allowed_emojis,
      "observed_reactions" => observed_reactions,
      "guidance" => @guidance
    }
  rescue
    _exception -> default_expression_context()
  catch
    _kind, _reason -> default_expression_context()
  end

  @impl true
  def resolve_emoji(expression_context, raw) when is_map(expression_context) do
    candidate = text(raw)
    allowed = List.wrap(expression_context["allowed_emojis"])

    cond do
      candidate == "" ->
        :error

      candidate in allowed ->
        {:ok, candidate}

      true ->
        down = String.downcase(candidate)

        case Enum.find(allowed, &(String.downcase(&1) == down)) do
          nil -> :error
          canonical -> {:ok, canonical}
        end
    end
  end

  def resolve_emoji(_context, _raw), do: :error

  defp default_expression_context do
    %{
      "standard_emojis" => @standard_emojis,
      "custom_emojis" => [],
      "allowed_emojis" => @standard_emojis,
      "observed_reactions" => [],
      "guidance" => @guidance
    }
  end

  defp load_observed_emojis(batch, connect, recent_context, opts) do
    current =
      case ProviderObservations.get_lark_suite_emojis(batch.provider, batch.connect_id) do
        {:ok, %{} = rec} -> rec
        _missing -> %{}
      end

    now_ms = SystemsClock.system_time(:millisecond)
    last_sampled = current["last_sampled_at"]

    needs_sample? =
      is_list(recent_context) and recent_context != [] and
        (not is_integer(last_sampled) or now_ms - last_sampled >= @sample_ttl_ms)

    if needs_sample? do
      case sample_recent_reactions(batch, connect, recent_context, opts) do
        {:ok, sampled_emojis} ->
          _ =
            ProviderObservations.record_lark_suite_emojis(
              batch.provider,
              batch.connect_id,
              sampled_emojis,
              mark_sampled: true
            )

          case ProviderObservations.get_lark_suite_emojis(batch.provider, batch.connect_id) do
            {:ok, %{} = refreshed} -> refreshed
            _ -> current
          end

        :none ->
          current
      end
    else
      current
    end
  end

  defp sample_recent_reactions(batch, connect, recent_context, opts) do
    bot_open_id = text(connect["bot_open_id"])

    message_ids =
      recent_context
      |> Enum.reverse()
      |> Enum.map(&text(&1["message_id"]))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(@max_sample_messages)

    {succeeded?, emojis} =
      Enum.reduce(message_ids, {false, []}, fn message_id, {ok?, acc} ->
        case call(
               batch,
               connect,
               "list_reactions",
               %{"message_id" => message_id, "page_size" => 20},
               opts
             ) do
          {:ok, %{"reactions" => reactions}} when is_list(reactions) ->
            found =
              Enum.flat_map(reactions, fn
                %{} = reaction ->
                  operator = if is_map(reaction["operator"]), do: reaction["operator"], else: %{}
                  op_type = text(operator["operator_type"])
                  op_id = text(operator["operator_id"])
                  bot? = op_type == "app" or (bot_open_id != "" and op_id == bot_open_id)
                  emoji = text(get_in(reaction, ["reaction_type", "emoji_type"]))
                  if not bot? and emoji != "", do: [emoji], else: []

                _ ->
                  []
              end)

            {true, acc ++ found}

          _unreadable ->
            {ok?, acc}
        end
      end)

    if succeeded?, do: {:ok, emojis}, else: :none
  end

  ## Effects

  @impl true
  def react(batch, connect, emoji, opts) do
    params = %{"message_id" => batch.target_message_id, "emoji_type" => emoji}
    call(batch, connect, "add_reaction", params, opts)
  end

  @impl true
  def reply(batch, connect, reply, opts) do
    params = %{
      "chat_id" => batch.chat_id,
      "reply_to" => batch.target_message_id,
      "reply_in_thread" => true,
      "text" => reply
    }

    call(batch, connect, "send_message", params, opts)
  end

  @doc "The Router input metadata of the batch's newest message, as a Feishu or Lark ingress sends."
  @impl true
  def router_metadata(batch, connect) do
    target =
      Enum.find(batch.messages_json, List.last(batch.messages_json) || %{}, fn message ->
        message["message_id"] == batch.target_message_id
      end)

    %{
      "provider" => batch.provider,
      "connect_id" => batch.connect_id,
      "app_name" => text(connect["app_name"]),
      "chat_id" => batch.chat_id,
      "chat_type" => "group",
      "message_id" => batch.target_message_id,
      "message_thread_id" => batch.thread_key,
      "source_sent_at_ms" => target["sent_at_ms"],
      "sender_open_id" => text(target["sender_id"]),
      "event_id" => "triage:" <> batch.id
    }
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
    |> Map.new()
    |> SalixIM.ProviderRecipientIdentity.put(connect)
  end

  @impl true
  def current?(batch, connect, opts) do
    if batch.thread_key != "" do
      with {:ok, page} <- live_page(batch, connect, "get_thread_replies", batch.thread_key, opts),
           {:ok, target} <- unchanged_target(page, batch),
           false <- left_target?(batch, connect, target) do
        not written_after?(page, target, batch)
      else
        _unprovable -> false
      end
    else
      # The chat's page lists thread roots only: once someone answers the
      # target in its own thread, that thread is read too.
      with {:ok, page} <- live_page(batch, connect, "get_chat_history", batch.chat_id, opts),
           {:ok, target} <- unchanged_target(page, batch),
           false <- left_target?(batch, connect, target),
           false <- written_after?(page, target, batch) do
        case text(target["thread_id"]) do
          "" ->
            true

          thread_id ->
            with {:ok, thread} <- live_page(batch, connect, "get_thread_replies", thread_id, opts),
                 {:ok, thread_target} <- unchanged_target(thread, batch),
                 false <- left_target?(batch, connect, thread_target) do
              not written_after?(thread, thread_target, batch)
            else
              _changed_or_unreadable -> false
            end
        end
      else
        _unprovable_or_answered -> false
      end
    end
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  # The newest page of a chat or thread, read live from the platform. A page
  # from the local message index (a chat the platform refuses to read) does
  # not record edits and recalls, so it proves nothing.
  defp live_page(batch, connect, operation, container_id, opts) do
    key = if operation == "get_chat_history", do: "chat_id", else: "thread_id"
    params = %{key => container_id, "page_size" => 20, "sort_type" => "ByCreateTimeDesc"}

    case call(batch, connect, operation, params, opts) do
      {:ok, %{"messages" => messages} = page} when is_list(messages) ->
        if is_nil(page["source"]),
          do: {:ok, Enum.filter(messages, &is_map/1)},
          else: :not_live

      _unreadable ->
        :unreadable
    end
  end

  # The target, still there, neither recalled nor edited. Absent: recalled, or
  # more than a page was written after it.
  defp unchanged_target(page, batch) do
    case Enum.find(page, &(text(&1["message_id"]) == batch.target_message_id)) do
      %{} = target ->
        if target["deleted"] == true or target["updated"] == true,
          do: :changed,
          else: {:ok, target}

      nil ->
        :changed
    end
  end

  # Whether a person or a bot (this one included) wrote after the target on
  # the page: someone answered or took it already. Newest first, so a message
  # listed before the target at the same millisecond came after it.
  defp written_after?(page, target, batch) do
    target? = &(text(&1["message_id"]) == batch.target_message_id)
    {before_target, _rest} = Enum.split_while(page, &(not target?.(&1)))

    Enum.any?(page, fn message ->
      not target?.(message) and message["deleted"] != true and
        text(get_in(message, ["sender", "sender_type"])) in ["user", "app", "bot"] and
        text(message["message_id"]) not in List.wrap(batch.message_ids) and
        (created_ms(message) > created_ms(target) or
           (created_ms(message) == created_ms(target) and message in before_target))
    end)
  end

  defp created_ms(message) do
    case Integer.parse(text(message["create_time"])) do
      {ms, ""} -> ms
      _missing -> 0
    end
  end

  @impl true
  def router_allowed?(_batch, _connect), do: true

  @impl true
  def router_reacts?, do: true

  # Read live; only an explicit `external: false` counts as inside.
  @impl true
  def external_chat?(batch, connect, opts) do
    case call(batch, connect, "get_chat", %{"chat_id" => batch.chat_id}, opts) do
      {:ok, %{"external" => false}} -> false
      _outside_or_unknown -> true
    end
  rescue
    _exception -> true
  catch
    _kind, _reason -> true
  end

  @doc false
  def operator_audience(batch, connect, opts) do
    sender_ids =
      batch.messages_json
      |> List.wrap()
      |> Enum.map(fn msg -> if is_map(msg), do: text(msg["sender_id"]), else: "" end)

    if sender_ids == [] or Enum.any?(sender_ids, &(&1 == "")) do
      :unknown
    else
      results =
        sender_ids
        |> Enum.uniq()
        |> Enum.map(&classify_operator_sender(batch, connect, &1, opts))

      cond do
        :external in results -> :external
        Enum.all?(results, &(&1 == :internal_only)) -> :internal_only
        true -> :unknown
      end
    end
  rescue
    _exception -> :unknown
  catch
    _kind, _reason -> :unknown
  end

  defp classify_operator_sender(batch, connect, open_id, opts) do
    if is_function(Keyword.get(opts, :provider_call), 5) do
      case call(batch, connect, "get_user", %{"user_id" => open_id}, opts) do
        {:ok, %{"user" => %{} = user}} ->
          SalixIM.OperatorAudience.classify_lark_user_record(user, "open_id", open_id, connect)

        {:error, :external} ->
          :external

        _other ->
          :unknown
      end
    else
      SalixIM.OperatorAudience.classify_lark_person(connect, "open_id", open_id, opts)
    end
  end

  @doc false
  def provider_call(batch, connect, operation, params, opts),
    do: call(batch, connect, operation, params, opts)

  @impl true
  def escalate(batch, connect, decision, opts) do
    delegator = Keyword.get(opts, :task_delegator, __MODULE__.TaskDelegator)

    if function_exported?(delegator, :delegate, 4),
      do: delegator.delegate(batch, connect, decision, opts),
      else: delegator.delegate(batch, connect, decision)
  end

  defp call(batch, connect, operation, params, opts) do
    scope = %{tool_call_id: "lark-triage:" <> batch.id}

    case Keyword.get(opts, :provider_call) do
      fun when is_function(fun, 5) ->
        fun.(batch.provider, batch.router_agent_id, connect, operation, params)

      nil ->
        module = if batch.provider == "feishu", do: Feishu, else: Lark

        module.call(
          batch.router_agent_id,
          connect,
          batch.provider <> "." <> operation,
          params,
          scope
        )
    end
  end

  ## Admin

  @impl true
  def valid_chat_id?(_connect, chat_id), do: Regex.match?(@chat_id, chat_id)

  @impl true
  def bot_identity(connect), do: connect["bot_open_id"]

  @impl true
  def overview_fields(_connect), do: %{}

  @impl true
  def list_chats(connect) do
    Enum.reduce_while(1..@max_chat_pages, {[], nil}, fn page, {acc, token} ->
      params = if token, do: %{"page_token" => token}, else: %{}

      case admin_call(connect, "list_chats", Map.put(params, "page_size", @chat_page_size)) do
        {:ok, %{"chats" => chats} = data} when is_list(chats) ->
          acc = acc ++ Enum.flat_map(chats, &listed_chat/1)
          next = present(data["next_page_token"])

          cond do
            data["has_more"] != true or is_nil(next) ->
              {:halt, {:ok, %{chats: acc, complete: true}}}

            page == @max_chat_pages ->
              {:halt, {:ok, %{chats: acc, complete: false}}}

            true ->
              {:cont, {acc, next}}
          end

        _error ->
          {:halt, {:error, :provider_unavailable}}
      end
    end)
  end

  # `im/v1/chats` lists group chats only; a dissolved one is left out.
  defp listed_chat(%{"chat_id" => "oc_" <> _ = id} = chat) do
    if chat["chat_status"] in [nil, "normal"],
      do: [%{chat_id: id, chat_name: present(chat["name"]) || ""}],
      else: []
  end

  defp listed_chat(_chat), do: []

  @impl true
  def one_chat(connect, chat_id) do
    with true <- Regex.match?(@chat_id, chat_id) || {:error, :invalid_request},
         {:ok, %{} = chat} <- admin_call(connect, "get_chat", %{"chat_id" => chat_id}),
         true <- chat["chat_mode"] in [nil, "group", "topic"] || {:error, :not_found} do
      {:ok,
       %{chats: [%{chat_id: chat_id, chat_name: present(chat["name"]) || ""}], complete: true}}
    else
      {:error, _reason} = error -> error
      _unreadable -> {:error, :not_found}
    end
  end

  @impl true
  def chat_name(connect, chat_id) do
    case admin_call(connect, "get_chat", %{"chat_id" => chat_id}) do
      {:ok, %{"name" => name}} -> present(name)
      _unreadable -> nil
    end
  end

  defp admin_call(%{"provider" => "feishu"} = connect, operation, params),
    do: Feishu.call(nil, connect, "feishu." <> operation, params)

  defp admin_call(%{"provider" => "lark"} = connect, operation, params),
    do: Lark.call(nil, connect, "lark." <> operation, params)

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil

  defmodule TaskDelegator do
    @moduledoc """
    Hands a triage investigation (Feishu, Lark or Slack) to the Group's
    read-only triage Worker in a private Task (`SalixIM.TaskPlacement.create_group_triage_task_conversation/4`).
    Nothing is written to the chat: no receipt, no card, no thread binding.
    The Task carries the chat scope the Worker's tools are held to, with
    whether the chat has outside members, read live (the adapter's
    `external_chat?/3`).
    The Task's result settles the batch (`SalixIM.GroupTriageTask`), and only
    a substantive one is ever sent, by the batch. A Group whose Worker cannot
    be placed gets no Task.
    """

    import SalixIM.GroupTriage, only: [text: 1, bounded: 2]

    alias SalixIM.TaskPlacement

    @max_content_bytes 12_000

    @spec delegate(map(), map(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
    def delegate(batch, connect, decision, opts \\ []) do
      attrs = %{
        "title" => decision.task_title,
        "content" =>
          Enum.join([decision.task_prompt, messages(batch), source(batch)], "\n\n")
          |> bounded(@max_content_bytes)
      }

      case TaskPlacement.create_group_triage_task_conversation(
             batch.group_id,
             batch.router_agent_id,
             attrs,
             %{
               provider: batch.provider,
               batch_id: batch.id,
               connect_id: batch.connect_id,
               chat_id: batch.chat_id,
               thread_key: batch.thread_key,
               external: external?(batch, connect, opts)
             }
           ) do
        {:ok, %{"conversation_id" => conversation_id}} -> {:ok, conversation_id}
        {:error, _reason} = error -> error
      end
    end

    # Whether the chat may have outside members: what the Worker may read
    # follows (`SalixAgent.GroupTriagePolicy`). The batch's own live read when
    # it was evaluated (`:external_chat`), else read now.
    defp external?(batch, connect, opts) do
      case Keyword.get(opts, :external_chat) do
        external when is_boolean(external) ->
          external

        nil ->
          SalixIM.GroupTriage.Adapter.for(batch.provider).external_chat?(batch, connect, opts)
      end
    end

    @doc false
    def source(batch) do
      platform =
        Map.fetch!(%{"feishu" => "Feishu", "lark" => "Lark", "slack" => "Slack"}, batch.provider)

      [
        "Source: #{platform} #{if(batch.provider == "slack", do: "channel", else: "group chat")}",
        if(batch.chat_name != "", do: " \"#{batch.chat_name}\""),
        " (chat_id #{batch.chat_id}, connect_id #{batch.connect_id}),",
        " message #{batch.target_message_id}",
        if(batch.thread_key != "", do: ", thread #{batch.thread_key}"),
        "."
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join()
    end

    defp messages(batch) do
      lines =
        Enum.map_join(batch.messages_json, "\n", fn message ->
          sender = text(message["sender_name"])
          "- #{if(sender == "", do: "someone", else: sender)}: #{text(message["text"])}"
        end)

      "Messages, oldest first:\n" <> lines
    end
  end
end
