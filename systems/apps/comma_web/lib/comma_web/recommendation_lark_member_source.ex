defmodule CommaWeb.RecommendationLarkMemberSource do
  @moduledoc """
  A member's Feishu or Lark for their Routine, read with their own sign-in
  (the bot app their scan made; `CommaWeb.PluginConnections`).

  Three relationships from the platform's own APIs, as the official
  larksuite/cli reads them: messages of the last seven days that mention the
  member (`im/v1/messages/search`, `is_at_me`), their direct messages of the
  same days, and calendar events of the next three days that wait for their
  answer. The newest message per chat stands for that chat, and a message
  the member sent is never one waiting for them.
  """

  alias CommaWeb.{
    RecommendationMemberRead,
    RecommendationSourceContext,
    RecommendationSourceQuote
  }

  @days 7
  @own_days 30
  @own_limit 40
  @event_days 3
  @search_page 40
  @chats 20
  @events 10
  @cache_table :comma_lark_chat_name_cache
  @chat_name_ttl_ms 3_600_000
  @chat_miss_ttl_ms 300_000
  @cache_max_entries 2_048
  @applink %{"feishu" => "https://applink.feishu.cn", "lark" => "https://applink.larksuite.com"}

  @doc false
  def im_url(provider, "oc_" <> _ = id), do: chat_url(provider, id)

  def im_url(provider, "om_" <> _ = id), do: "#{@applink[provider]}/client/message/open?id=#{id}"

  def im_url(provider, "omt_" <> _ = id) do
    domain = if provider == "feishu", do: "feishu.cn", else: "larksuite.com"
    "https://www.#{domain}/messenger/thread/#{id}"
  end

  defp chat_url(provider, chat),
    do: "#{@applink[provider]}/client/chat/open?openChatId=#{URI.encode_www_form(chat)}"

  @doc false
  def clear_cache do
    if SystemsRuntime.ETS.whereis(@cache_table) != :undefined do
      SystemsRuntime.ETS.delete_all_objects(@cache_table)
    end

    :ok
  end

  @doc """
  Reads with `request.(method, path, options)`, where `path` starts at the
  platform's `/open-apis` and the answer is the body's `data`. The token's
  user must be the member the grant was made for (`identity`).
  """
  def read(provider, request, now, identity, opts \\ [])

  def read(provider, request, now, %{"provider_user_id" => me} = _identity, opts)
      when is_map_key(@applink, provider) and is_binary(me) do
    disabled = Keyword.get(opts, :disabled_capabilities, [])
    allow_im? = "im_read" not in disabled
    allow_calendar? = "calendar" not in disabled

    with {:ok, %{"open_id" => ^me}} <- request.(:get, "/authen/v1/user_info", []) do
      since = DateTime.add(now, -@days * 86_400, :second)

      tasks =
        if(allow_im?,
          do: [
            {:mentions, {:search, %{"is_at_me" => true}}},
            {:direct, {:search, %{"chat_type" => "p2p"}}}
          ],
          else: []
        ) ++ if(allow_calendar?, do: [{:events, :events}], else: [])

      if tasks == [] do
        {:ok,
         RecommendationMemberRead.warn(
           %{"messages" => %{"matches" => []}, "memberRelation" => "involves_you"},
           []
         )}
      else
        results =
          RecommendationMemberRead.map(
            tasks,
            fn
              {tag, {:search, filter}} -> {tag, search(request, filter, since, now)}
              {tag, :events} -> {tag, events(request, now)}
            end,
            3
          )
          |> Map.new()

        reads = Map.values(results)

        if Enum.all?(reads, &match?({:error, _}, &1)) do
          hd(reads)
        else
          mentions = Map.get(results, :mentions, {:ok, []})
          direct = Map.get(results, :direct, {:ok, []})
          events = Map.get(results, :events, {:ok, []})

          {message_records, group_failure, direct_failure, chat_name_failure} =
            if allow_im? do
              ids =
                (ids(mentions) ++ ids(direct))
                |> Enum.uniq()
                |> Enum.take(50)

              # Group and direct messages need different scopes: a batch of each, so
              # a scope one lacks leaves the other readable.
              direct_ids = MapSet.new(ids(direct))
              {direct_ids, group_ids} = Enum.split_with(ids, &MapSet.member?(direct_ids, &1))
              {group_messages, group_failure} = messages(request, group_ids)
              {direct_messages, direct_failure} = messages(request, direct_ids)
              relation = Map.new(ids(direct), &{&1, "direct_message_to_you"})

              direct_matches =
                direct_messages
                |> Enum.reject(&(&1["deleted"] == true))
                |> Enum.sort_by(&timestamp(&1["create_time"]), :desc)
                |> Enum.uniq_by(& &1["chat_id"])
                |> Enum.reject(&(get_in(&1, ["sender", "id"]) == me))

              group_matches =
                group_messages
                |> Enum.reject(&(&1["deleted"] == true or get_in(&1, ["sender", "id"]) == me))
                |> Enum.sort_by(&timestamp(&1["create_time"]), :desc)
                |> Enum.uniq_by(& &1["chat_id"])

              matches =
                (direct_matches ++ group_matches)
                |> Enum.sort_by(&timestamp(&1["create_time"]), :desc)
                |> Enum.uniq_by(& &1["chat_id"])
                |> Enum.take(@chats)

              {records, chat_name_failure} =
                case chat_meta(provider, me, request, Enum.map(matches, & &1["chat_id"])) do
                  {:ok, metas} ->
                    {Enum.flat_map(matches, fn message ->
                       message_record(
                         provider,
                         message,
                         Map.get(relation, message["message_id"], "mentioned_you"),
                         metas[message["chat_id"]]
                       )
                     end), nil}

                  {:error, reason} ->
                    # A transient chat-name failure must not emit nameless messages
                    # whose context differs from steady state and drifts fingerprints.
                    {[], reason}
                end

              {records, group_failure, direct_failure, chat_name_failure}
            else
              {[], nil, nil, nil}
            end

          records = message_records ++ Enum.flat_map(list(events), &event_record/1)

          failures =
            for({:error, reason} <- reads, do: reason) ++
              List.wrap(group_failure) ++
              List.wrap(direct_failure) ++ List.wrap(chat_name_failure)

          {:ok,
           RecommendationMemberRead.warn(
             %{"messages" => %{"matches" => records}, "memberRelation" => "involves_you"},
             failures
           )}
        end
      end
    else
      {:ok, _other_user} -> {:error, :member_source_identity_mismatch}
      {:error, _} = error -> error
    end
  end

  def read(_provider, _request, _now, _identity, _opts),
    do: {:error, :member_identity_unavailable}

  @doc """
  Bounded read of the member's own sent Feishu/Lark messages of the last
  #{@own_days} days (`from_ids: [me]`), formatted like Slack `ownMessages` for
  portrait enrichment.
  """
  def own_messages(provider, request, now, %{"provider_user_id" => me} = _identity)
      when is_map_key(@applink, provider) and is_binary(me) do
    with {:ok, %{"open_id" => ^me} = user} <- request.(:get, "/authen/v1/user_info", []),
         since = DateTime.add(now, -@own_days * 86_400, :second),
         {:ok, message_ids} <- search(request, %{"from_ids" => [me]}, since, now) do
      handle =
        Enum.find(
          [user["name"], user["en_name"]],
          &(is_binary(&1) and String.trim(&1) != "")
        )

      subject =
        %{"provider_user_id" => me, "handle" => handle}
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      case Enum.take(message_ids, @own_limit) do
        [] ->
          {:ok, [], subject}

        ids ->
          {raw_messages, failure} = messages(request, ids)

          if raw_messages == [] and not is_nil(failure) do
            {:error, failure}
          else
            own =
              raw_messages
              |> Enum.filter(fn msg ->
                is_map(msg) and get_in(msg, ["sender", "id"]) == me and msg["deleted"] != true and
                  is_binary(msg["chat_id"]) and msg["chat_id"] != "" and text(msg) != ""
              end)
              |> Enum.sort_by(&timestamp(&1["create_time"]), :desc)

            names =
              case chat_names(provider, me, request, Enum.map(own, & &1["chat_id"])) do
                {:ok, map} -> map
                {:error, _} -> %{}
              end

            formatted =
              Enum.map(own, fn msg ->
                chat = msg["chat_id"]

                %{
                  "source" => provider,
                  "text" => text(msg),
                  "ts" => message_time(msg["create_time"]),
                  "permalink" => chat_url(provider, chat),
                  "channel" => names[chat]
                }
                |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
              end)

            {:ok, formatted, subject}
          end
      end
    else
      {:ok, _other_user} -> {:error, :member_source_identity_mismatch}
      {:error, _} = error -> error
    end
  end

  def own_messages(_provider, _request, _now, _identity),
    do: {:error, :member_identity_unavailable}

  defp search(request, filter, since, now) do
    body = %{
      "query" => "",
      "filter" =>
        Map.put(filter, "time_range", %{
          "start_time" => search_time(since),
          "end_time" => search_time(now)
        })
    }

    with {:ok, data} <-
           request.(:post, "/im/v1/messages/search",
             params: [page_size: @search_page],
             json: body
           ) do
      {:ok,
       for(%{"meta_data" => %{"message_id" => id}} <- list(data["items"]), is_binary(id), do: id)}
    end
  end

  # Feishu/Lark `/im/v1/messages/search` expects RFC3339 timestamps truncated
  # to whole seconds with an explicit timezone offset (e.g. `+00:00`).
  defp search_time(%DateTime{} = dt) do
    dt
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
    |> String.replace_suffix("Z", "+00:00")
  end

  # Invitations the member has not answered, cancelled ones aside.
  defp events(request, now) do
    with {:ok, data} <-
           request.(:get, "/calendar/v4/calendars/primary/events/instance_view",
             params: [
               start_time: DateTime.to_unix(now),
               end_time: DateTime.to_unix(DateTime.add(now, @event_days * 86_400, :second))
             ]
           ) do
      {:ok,
       data["items"]
       |> list()
       |> Enum.filter(&(&1["self_rsvp_status"] == "needs_action" and &1["status"] != "cancelled"))
       |> Enum.take(@events)}
    end
  end

  defp messages(_request, []), do: {[], nil}

  defp messages(request, ids) do
    params = [with_sender_name: true] ++ Enum.map(ids, &{:message_ids, &1})

    case request.(:get, "/im/v1/messages/mget", params: params) do
      {:ok, data} -> {list(data["items"]), nil}
      {:error, reason} -> {[], reason}
    end
  end

  # Names are context only when permanently unavailable (e.g. missing scope),
  # which stays constant across polls. A transient failure returns an error so
  # messages are not re-emitted without chat names and re-judged twice.
  defp chat_names(provider, me, request, chat_ids) do
    case chat_meta(provider, me, request, chat_ids) do
      {:ok, metas} ->
        names =
          for {id, {name, _mode}} <- metas,
              is_binary(name) and name != "",
              into: %{},
              do: {id, name}

        {:ok, names}

      {:error, _} = error ->
        error
    end
  end

  defp chat_meta(_provider, _me, _request, []), do: {:ok, %{}}

  defp chat_meta(provider, me, request, chat_ids) do
    unique_ids = chat_ids |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

    {cached, misses} =
      Enum.reduce(unique_ids, {%{}, []}, fn id, {hits, missing} ->
        case cache_get({:chat_meta, provider, me, id}) do
          {:ok, :not_found} -> {hits, missing}
          {:ok, meta} -> {Map.put(hits, id, meta), missing}
          :miss -> {hits, [id | missing]}
        end
      end)

    case Enum.reverse(misses) do
      [] ->
        {:ok, cached}

      uncached ->
        case request.(:post, "/im/v1/chats/batch_query",
               params: [user_id_type: "open_id"],
               json: %{"chat_ids" => uncached}
             ) do
          {:ok, data} ->
            fetched =
              for %{"chat_id" => id} = chat <- list(data["items"]),
                  is_binary(id),
                  meta = {trimmed_or_nil(chat["name"]), trimmed_or_nil(chat["chat_mode"])},
                  meta != {nil, nil},
                  into: %{},
                  do: {id, meta}

            Enum.each(uncached, fn id ->
              case Map.fetch(fetched, id) do
                {:ok, meta} ->
                  cache_put({:chat_meta, provider, me, id}, meta, @chat_name_ttl_ms)

                :error ->
                  cache_put({:chat_meta, provider, me, id}, :not_found, @chat_miss_ttl_ms)
              end
            end)

            {:ok, Map.merge(cached, fetched)}

          {:error, reason} ->
            if RecommendationMemberRead.transient?(reason),
              do: {:error, reason},
              else: {:ok, cached}
        end
    end
  end

  defp trimmed_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed_or_nil(_value), do: nil

  defp message_record(provider, %{"chat_id" => chat} = message, relation, chat_meta)
       when is_binary(chat) do
    {chat_name, chat_mode} =
      case chat_meta do
        {name, mode} -> {name, mode}
        name when is_binary(name) -> {name, nil}
        _ -> {nil, nil}
      end

    raw_chat_type = chat_mode || trimmed_or_nil(message["chat_type"])

    chat_type =
      cond do
        relation == "direct_message_to_you" or raw_chat_type == "p2p" -> "p2p"
        raw_chat_type in ~w(group topic) -> "group"
        true -> nil
      end

    text = text(message)
    sender = get_in(message, ["sender", "sender_name"]) || get_in(message, ["sender", "id"])

    if text == "" do
      []
    else
      [
        %{
          "text" => text,
          "permalink" => chat_url(provider, chat),
          "messageTimestamp" => message_time(message["create_time"]),
          "memberRelation" => relation,
          "chat" => chat_name,
          "sender" => sender
        }
        |> then(fn map ->
          if is_binary(chat_name) and chat_name != "",
            do: Map.put(map, "channelName", chat_name),
            else: map
        end)
        |> then(fn map ->
          if is_binary(chat_type),
            do: Map.put(map, "chatType", chat_type),
            else: map
        end)
        |> then(fn map ->
          msg_id = message["message_id"]
          thread_id = message["thread_id"]

          map
          |> then(
            &if(is_binary(msg_id) and String.starts_with?(msg_id, "om_"),
              do: Map.put(&1, "messageId", msg_id),
              else: &1
            )
          )
          |> then(
            &if(is_binary(thread_id) and String.starts_with?(thread_id, "omt_"),
              do: Map.put(&1, "threadId", thread_id),
              else: &1
            )
          )
        end)
        |> RecommendationSourceContext.attach(~w(sender chat text), "message")
        |> RecommendationSourceQuote.put(title: chat_name, author: sender, body: {:plain, text})
      ]
    end
  end

  defp message_record(_provider, _message, _relation, _chat_meta), do: []

  defp event_record(%{"summary" => summary, "app_link" => link} = event)
       when is_binary(summary) and summary != "" and is_binary(link) do
    if String.starts_with?(link, "https://") do
      [
        %{
          "text" => summary,
          "permalink" => link,
          "start" => iso_seconds(get_in(event, ["start_time", "timestamp"])),
          "end" => iso_seconds(get_in(event, ["end_time", "timestamp"])),
          "memberRelation" => "invited_you"
        }
        |> RecommendationSourceContext.attach(~w(text start end), "calendar_event")
        |> RecommendationSourceQuote.put(title: summary)
      ]
    else
      []
    end
  end

  defp event_record(_event), do: []

  defp text(%{"msg_type" => kind, "body" => %{"content" => content}} = message)
       when kind in ~w(text post interactive file image merge_forward) and is_binary(content) do
    case {kind, Jason.decode(content)} do
      {"text", {:ok, %{"text" => text}}} when is_binary(text) ->
        message
        |> mentions()
        |> Enum.reduce(text, fn {key, name}, text -> String.replace(text, key, "@" <> name) end)

      {"post", {:ok, %{} = post}} ->
        post_text(post)

      {"interactive", {:ok, %{} = card}} ->
        interactive_card_text(card)

      {"file", {:ok, %{"file_name" => name}}} when is_binary(name) and name != "" ->
        "[File] " <> name

      {"image", {:ok, %{"image_key" => key}}} when is_binary(key) and key != "" ->
        "[Image]"

      {"merge_forward", {:ok, _}} ->
        "[Forwarded chat history]"

      _ ->
        ""
    end
    |> String.trim()
    |> String.slice(0, 1_200)
  end

  defp text(_message), do: ""

  defp interactive_card_text(card) when is_map(card) do
    title =
      get_in(card, ["header", "title", "content"]) ||
        card["title"] || ""

    elements =
      (card["elements"] || get_in(card, ["body", "elements"]) || [])
      |> List.wrap()
      |> Enum.flat_map(&extract_card_strings/1)

    [title | elements]
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join("\n")
  end

  defp extract_card_strings(%{"content" => c}) when is_binary(c), do: [c]
  defp extract_card_strings(%{"text" => t}) when is_binary(t), do: [t]
  defp extract_card_strings(%{"text" => %{"content" => c}}) when is_binary(c), do: [c]

  defp extract_card_strings(%{"fields" => fields}) when is_list(fields) do
    Enum.flat_map(fields, &extract_card_strings/1)
  end

  defp extract_card_strings(%{"elements" => els}) when is_list(els) do
    Enum.flat_map(els, &extract_card_strings/1)
  end

  defp extract_card_strings(list) when is_list(list) do
    Enum.flat_map(list, &extract_card_strings/1)
  end

  defp extract_card_strings(_), do: []

  defp post_text(%{"content" => paragraphs} = post) when is_list(paragraphs) do
    body =
      Enum.map_join(paragraphs, "\n", fn
        elements when is_list(elements) ->
          Enum.map_join(elements, fn
            %{"tag" => "text", "text" => text} when is_binary(text) -> text
            %{"tag" => "a", "text" => text} when is_binary(text) -> text
            %{"tag" => "at", "user_name" => name} when is_binary(name) -> "@" <> name
            _ -> ""
          end)

        _ ->
          ""
      end)

    case post["title"] do
      title when is_binary(title) and title != "" -> title <> "\n" <> body
      _ -> body
    end
  end

  # A post sent in several languages keys each by its locale.
  defp post_text(post) when is_map(post) do
    case Enum.find(Map.values(post), &match?(%{"content" => [_ | _]}, &1)) do
      nil -> ""
      localized -> post_text(localized)
    end
  end

  defp mentions(message) do
    for %{"key" => key, "name" => name} <- list(message["mentions"]),
        is_binary(key) and is_binary(name),
        do: {key, name}
  end

  defp ids({:ok, ids}) when is_list(ids), do: ids
  defp ids(_read), do: []

  defp list({:ok, items}) when is_list(items), do: items
  defp list(items) when is_list(items), do: items
  defp list(_), do: []

  defp timestamp(value) when is_binary(value) do
    case Integer.parse(value) do
      {ms, ""} -> ms
      _ -> 0
    end
  end

  defp timestamp(_value), do: 0

  @doc false
  def message_time(ms) do
    with value when value > 0 <- timestamp(ms),
         {:ok, time} <- DateTime.from_unix(value, :millisecond) do
      DateTime.to_iso8601(time)
    else
      _ -> nil
    end
  end

  defp iso_seconds(seconds) do
    case timestamp(seconds) do
      0 -> nil
      value -> value |> DateTime.from_unix!() |> DateTime.to_iso8601()
    end
  end

  defp ensure_cache_table do
    case SystemsRuntime.ETS.whereis(@cache_table) do
      :undefined ->
        try do
          SystemsRuntime.ETS.new(@cache_table, [
            :named_table,
            :public,
            :set,
            read_concurrency: true
          ])
        rescue
          ArgumentError -> @cache_table
        end

      _ref ->
        @cache_table
    end
  end

  defp cache_get(key) do
    ensure_cache_table()
    now = SystemsClock.monotonic_time(:millisecond)

    case SystemsRuntime.ETS.lookup(@cache_table, key) do
      [{^key, value, expires_at}] when expires_at > now -> {:ok, value}
      _ -> :miss
    end
  end

  defp cache_put(key, value, ttl_ms) do
    ensure_cache_table()
    now = SystemsClock.monotonic_time(:millisecond)

    if SystemsRuntime.ETS.info(@cache_table, :size) >= @cache_max_entries do
      SystemsRuntime.ETS.select_delete(@cache_table, [
        {{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}
      ])

      if SystemsRuntime.ETS.info(@cache_table, :size) >= @cache_max_entries do
        SystemsRuntime.ETS.delete_all_objects(@cache_table)
      end
    end

    SystemsRuntime.ETS.insert(@cache_table, {key, value, now + ttl_ms})
    :ok
  end
end
