defmodule CommaWeb.RecommendationSlackMemberSource do
  @moduledoc false

  alias CommaWeb.{RecommendationMemberRead, SlackLocalMirror, SlackWebAPI}

  @own_days 30
  @own_count 100
  @max_own_pages 3
  @mentions_limit 30
  @direct_limit 30
  @threads_limit 30
  @max_search_pages 3
  @channel_after_window 3_600
  @target_count 20
  @per_target 5
  @targets_total 10
  @target_bytes 600
  @message_chars 1_200
  @message_preamble_chars 360
  @mention ~r/<@([UW][A-Z0-9]+)>/
  @channel_mention ~r/<#([CG][A-Z0-9]+)(?:\|([^>]*))?>/
  @permalink_channel ~r</archives/([CG][A-Z0-9]+)/p\d+>
  @named_most 20
  # A channel message that asks someone for something or broadcasts to the channel.
  @asks ~r/[?？]|请|谁|帮忙|麻烦|能否|能不能|可不可以|有没有|啥时候|什么时候|怎么(?:办|搞|弄|改|用|样|回事)|(?:看|确认|处理|查|修|合|发|review)一?下|(?:吗|呢|么)(?:[\s!！。.~～]*$)|please|can you|could you|would you|\bptal\b|<!(?:here|channel|everyone|subteam\^)/iu

  # Three direct relationships from the last seven days: messages that mention
  # the member, direct messages (1:1 and multi-party DMs where someone else spoke
  # last), and threads the member joined whose latest message is from someone
  # else. Option `targets` (`CommaWeb.MemberPortrait.targets/1`) adds the last
  # day of the channels where the member's work is reported; `targeted/7` keeps
  # bot posts and requests, at most #{@targets_total}.
  def read(request, now, expected_subject \\ nil, opts \\ []) do
    targets = opts[:targets] || %{}
    tenant_id = opts[:tenant_id]
    token_fingerprint = opts[:token_fingerprint]

    with {:ok, auth} <-
           SlackLocalMirror.auth_test(tenant_id, expected_subject, token_fingerprint, fn ->
             request.("GET", SlackWebAPI.url("auth.test"), [])
           end),
         true <- auth["ok"] == true and is_nil(auth["bot_id"]),
         user when is_binary(user) <- auth["user_id"],
         team when is_binary(team) <- auth["team_id"],
         true <- Regex.match?(~r/^[UW][A-Z0-9]+$/, user) and Regex.match?(~r/^T[A-Z0-9]+$/, team),
         :ok <- verify_subject(user, team, expected_subject),
         after_date = now |> DateTime.add(-604_800, :second) |> DateTime.to_date(),
         # Use a 2-day lookback for Slack `after:YYYY-MM-DD` (which Slack evaluates in
         # the member's local timezone) so neither UTC midnight nor UTC-8 evenings hit a
         # future-date blackout window.
         since = now |> DateTime.add(-172_800, :second) |> DateTime.to_date(),
         {:ok, [mentions, direct, threads, own], failures} <-
           slack_read_searches(request, user, after_date),
         _ = SlackLocalMirror.register_channels(team, user, mentions ++ direct ++ threads ++ own),
         {:ok, in_places, place_failures} <-
           target_searches(
             request,
             targets,
             now,
             since,
             tenant_id,
             team,
             user
           ) do
      failures = failures ++ place_failures
      own_activity = own_reply_index(own ++ threads ++ direct, user)

      mentions =
        mentions
        |> mention_candidates(user)
        |> Enum.reject(&already_replied?(&1, own_activity))
        |> Enum.take(@mentions_limit)
        |> Enum.map(&Map.put(&1, "memberRelation", "mentioned_you"))

      # Newest first, so the first message per conversation or thread is its latest.
      direct =
        direct
        |> direct_candidates(user)
        |> Enum.reject(&already_replied?(&1, own_activity, match_mpim_channel: true))
        |> Enum.take(@direct_limit)
        |> Enum.map(&Map.put(&1, "memberRelation", "direct_message_to_you"))

      # All threads the member already participates in (including ones where
      # they spoke last, so `targeted/7` never resurfaces closed threads).
      joined =
        (threads ++ own)
        |> Enum.flat_map(fn message ->
          case {get_in(message, ["channel", "id"]), slack_thread(message)} do
            {channel, thread} when is_binary(channel) and is_binary(thread) ->
              [{channel, thread}]

            _ ->
              []
          end
        end)
        |> MapSet.new()

      threads =
        threads
        |> thread_candidates(user)
        |> Enum.reject(&already_replied?(&1, own_activity))
        |> Enum.take(@threads_limit)
        |> Enum.map(&Map.put(&1, "memberRelation", "replied_in_your_thread"))

      targeted_items =
        in_places
        |> targeted(request, user, joined, own_activity, targets["terms"] || [], team)
        |> Enum.take(@targets_total)

      # A message in two lists keeps its stronger relation and its full text:
      # `targeted/7` shortens its own copies.
      {lists, _seen} =
        [mentions, direct, threads, targeted_items]
        |> Enum.map_reduce(MapSet.new(), fn list, seen ->
          kept = Enum.reject(list, &MapSet.member?(seen, &1["permalink"]))
          {kept, Enum.reduce(kept, seen, &MapSet.put(&2, &1["permalink"]))}
        end)

      matches =
        interleave(lists)
        |> Enum.uniq_by(& &1["permalink"])
        |> Enum.map(&normalize_match_text(&1, user))

      {names, bot_ids, avatars} = mention_users(request, team, matches)
      c_names = channel_names(request, team, user, matches)

      selected =
        Enum.map(matches, fn item ->
          neighbors =
            Map.new(~w(previous_2 previous next next_2), fn key ->
              {key, compact_neighbor(item[key])}
            end)

          # The sender is the handle the search returns, not a looked-up name:
          # a failed lookup would change the item's context and judge it again.
          # Keep immutable prior neighbors ahead of `next`/`next_2` so later
          # channel chatter never shifts the prefix or truncates prior context.
          context =
            neighbors
            |> Map.put("sender", item["username"])
            |> CommaWeb.RecommendationSourceContext.attach(
              ~w(sender previous_2 previous next next_2),
              "search_neighbors"
            )
            |> Map.fetch!("context")

          channel_name = resolved_channel_name(item, c_names)
          item_users = item_user_names(item, neighbors, names)
          item_bots = item_bot_user_ids(item, neighbors, bot_ids)
          item_channels = item_channel_names(item, neighbors, c_names)

          group_dm? =
            get_in(item, ["channel", "is_mpim"]) == true and
              item["memberRelation"] == "direct_message_to_you"

          item
          |> Map.take(~w(text ts permalink memberRelation))
          |> Map.put("context", context)
          |> then(fn map ->
            if group_dm?, do: Map.put(map, "groupDm", true), else: map
          end)
          |> then(fn map ->
            if is_binary(channel_name) and channel_name != "",
              do: Map.put(map, "channelName", channel_name),
              else: map
          end)
          |> then(fn map ->
            if item_users != %{}, do: Map.put(map, "userNames", item_users), else: map
          end)
          |> then(fn map ->
            if item_bots != [], do: Map.put(map, "botUserIds", item_bots), else: map
          end)
          |> then(fn map ->
            if item_channels != %{}, do: Map.put(map, "channelNames", item_channels), else: map
          end)
          |> CommaWeb.RecommendationSourceQuote.put(
            author: item["username"],
            author_avatar_url: avatars[item["user"]],
            body: {:slack, named(item["text"], names, c_names)}
          )
        end)

      {:ok,
       RecommendationMemberRead.warn(
         %{"messages" => %{"matches" => selected}, "memberRelation" => "involves_you"},
         failures
       ), %{"provider_user_id" => user, "provider_workspace_id" => team}}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  @own_threads 15
  @own_replies 6
  @reply_chars 400

  @doc """
  The member's own messages from the last #{@own_days} days, newest first, each
  with the text of the thread it answered: what the member said and did, the
  evidence of their portrait (`CommaWeb.MemberPortrait`). At most
  #{@own_threads} threads are read.

  Option `replies: true` also reads the threads the member started and gives
  each message the thread's later messages (`"replies"`, at most
  #{@own_replies}, each `"from"` `you` or `other`), so a reader can tell
  whether someone answered (`CommaWeb.OpenThreads`).
  """
  def own_messages(request, now, expected_subject \\ nil, opts \\ []) do
    replies? = Keyword.get(opts, :replies, false)
    since_ts = Keyword.get(opts, :since_ts)
    max_pages = if is_binary(since_ts), do: @max_own_pages, else: 1

    done? =
      if is_binary(since_ts),
        do: fn matches ->
          matches != [] and not ts_after?(List.last(matches)["ts"], since_ts)
        end,
        else: fn _matches -> true end

    tenant_id = Keyword.get(opts, :tenant_id)
    token_fingerprint = Keyword.get(opts, :token_fingerprint)

    with {:ok, auth} <-
           SlackLocalMirror.auth_test(tenant_id, expected_subject, token_fingerprint, fn ->
             request.("GET", SlackWebAPI.url("auth.test"), [])
           end),
         true <- auth["ok"] == true and is_nil(auth["bot_id"]),
         user when is_binary(user) <- auth["user_id"],
         team when is_binary(team) <- auth["team_id"],
         :ok <- verify_subject(user, team, expected_subject),
         after_date = now |> DateTime.add(-@own_days * 86_400, :second) |> DateTime.to_date(),
         {:ok, matches} <-
           slack_search(
             request,
             {"from:<@#{user}> after:#{after_date}", @own_count, max_pages, done?}
           ) do
      _ = SlackLocalMirror.register_channels(team, user, matches)
      own = Enum.filter(matches, &(&1["user"] == user))

      # Only enrich messages newer than `since_ts` so hourly incremental runs
      # spend zero `conversations.replies` / `conversations.info` calls on idle periods.
      read_targets =
        if is_binary(since_ts),
          do: Enum.filter(own, &ts_after?(&1["ts"], since_ts)),
          else: own

      read =
        read_targets
        |> Enum.flat_map(fn message ->
          case {get_in(message, ["channel", "id"]), own_thread(message, replies?)} do
            {channel, thread} when is_binary(channel) and is_binary(thread) -> [{channel, thread}]
            _ -> []
          end
        end)
        |> Enum.uniq()
        |> Enum.take(@own_threads)
        # Thread reads with replies go one at a time and take a smaller page,
        # to lower the load on the shared conversations.replies allowance.
        |> RecommendationMemberRead.map(
          &thread_read(request, &1, replies?, Keyword.get(opts, :tenant_id), team),
          if(replies?, do: 1, else: 3)
        )
        |> Enum.flat_map(fn
          {:ok, key, messages} -> [{key, messages}]
          _ -> []
        end)
        |> Map.new()

      parents =
        Map.new(read, fn {key, [first | _]} -> {key, String.slice(first["text"], 0, 1_200)} end)

      {own, c_names} =
        if replies? or is_binary(since_ts) do
          {own, channel_names(request, team, user, read_targets)}
        else
          {verify_portrait_channels(request, own), %{}}
        end

      {:ok,
       Enum.map(own, fn message ->
         key = {get_in(message, ["channel", "id"]), slack_thread(message)}
         thread = {get_in(message, ["channel", "id"]), own_thread(message, replies?)}

         direct? =
           get_in(message, ["channel", "is_im"]) == true or
             get_in(message, ["channel", "is_mpim"]) == true

         channel =
           if direct?,
             do: get_in(message, ["channel", "name"]),
             else: resolved_channel_name(message, c_names)

         %{
           "text" => message["text"],
           "ts" => message["ts"],
           "permalink" => message["permalink"],
           "channel" => channel,
           "source" => "slack",
           "direct" => direct?,
           "public" => public_message?(message),
           "thread" => parents[key],
           "replies" => if(replies?, do: later(read[thread], message["ts"], user))
         }
         |> Map.reject(fn {_key, value} -> value in [nil, []] end)
       end),
       %{"provider_user_id" => user, "provider_workspace_id" => team, "handle" => auth["user"]}}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  @doc """
  The messages of each tracked thread after its checked ts, read one thread
  at a time: `threads` maps an ID to `{channel, thread_ts, since}`. Returns
  the ID to its new messages (`"ts"`, `"from"` `you` or `other`, `"text"`),
  at most #{@own_replies * 2} each; a thread that cannot be read is left out
  (`CommaWeb.OpenThreads`).
  """
  def thread_news(request, threads, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id)
    workspace_id = Keyword.get(opts, :workspace_id)
    user_id = Keyword.get(opts, :user_id)
    token_fingerprint = Keyword.get(opts, :token_fingerprint)

    expected_subject =
      if is_binary(user_id) and is_binary(workspace_id),
        do: %{"provider_user_id" => user_id, "provider_workspace_id" => workspace_id},
        else: nil

    with {:ok, %{"ok" => true, "user_id" => user} = auth} when is_binary(user) <-
           SlackLocalMirror.auth_test(tenant_id, expected_subject, token_fingerprint, fn ->
             request.("GET", SlackWebAPI.url("auth.test"), [])
           end) do
      team = workspace_id || auth["team_id"]

      {:ok,
       threads
       |> Enum.to_list()
       |> RecommendationMemberRead.map(&thread_since(request, &1, user, tenant_id, team), 1)
       |> Enum.flat_map(fn
         {:ok, id, messages} -> [{id, messages}]
         _ -> []
       end)
       |> Map.new()}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  defp thread_since(request, {id, {channel, thread, since}}, user, tenant_id, team) do
    url =
      SlackWebAPI.url("conversations.replies", %{
        "channel" => channel,
        "ts" => thread,
        "oldest" => since,
        "inclusive" => "false",
        "limit" => 15
      })

    case local_or_slack_get(request, tenant_id, team, url, max_bytes: 200_000) do
      {:ok, %{"ok" => true, "messages" => messages}} when is_list(messages) ->
        replies =
          messages
          |> Enum.filter(&(is_binary(&1["text"]) and ts_after?(&1["ts"], since)))
          |> Enum.take(@own_replies * 2)

        found =
          if replies == [] and since == thread and String.starts_with?(channel, "C"),
            do: channel_after_since(request, channel, since, tenant_id, team),
            else: replies

        {:ok, id,
         Enum.map(
           found,
           &%{
             "ts" => &1["ts"],
             "from" => if(&1["user"] == user and is_nil(&1["bot_id"]), do: "you", else: "other"),
             "text" => String.slice(&1["text"], 0, @reply_chars)
           }
         )}

      _ ->
        :error
    end
  end

  # A top-level channel message may be answered straight in the channel rather
  # than in a Slack thread; read the hour after it when no thread reply exists.
  defp channel_after_since(request, channel, since, tenant_id, team) do
    with {seconds, _} <- Integer.parse(since),
         url =
           SlackWebAPI.url("conversations.history", %{
             "channel" => channel,
             "oldest" => since,
             "latest" => Integer.to_string(seconds + @channel_after_window),
             "limit" => 15
           }),
         {:ok, %{"ok" => true, "messages" => messages} = body} when is_list(messages) <-
           local_or_slack_get(request, tenant_id, team, url, max_bytes: 200_000) do
      messages =
        if body["has_more"] == true do
          narrow_url =
            SlackWebAPI.url("conversations.history", %{
              "channel" => channel,
              "oldest" => since,
              "latest" => Integer.to_string(seconds + 600),
              "limit" => 50
            })

          case local_or_slack_get(request, tenant_id, team, narrow_url, max_bytes: 200_000) do
            {:ok, %{"ok" => true, "messages" => [_ | _] = narrow}} -> narrow
            _ -> messages
          end
        else
          messages
        end

      messages
      |> Enum.reverse()
      |> Enum.filter(fn message ->
        is_binary(message["text"]) and ts_after?(message["ts"], since) and
          (is_nil(message["thread_ts"]) or message["thread_ts"] == message["ts"])
      end)
      |> Enum.take(@own_replies * 2)
    else
      _ -> []
    end
  end

  defp mention_candidates(matches, user) do
    Enum.filter(matches, &(String.contains?(&1["text"], "<@#{user}>") and &1["user"] != user))
  end

  defp direct_candidates(matches, user) do
    im =
      matches
      |> Enum.filter(&(get_in(&1, ["channel", "is_im"]) == true))
      |> Enum.uniq_by(&get_in(&1, ["channel", "id"]))
      |> Enum.reject(&(&1["user"] == user))

    mpim =
      matches
      |> Enum.filter(&(get_in(&1, ["channel", "is_mpim"]) == true))
      |> Enum.uniq_by(&get_in(&1, ["channel", "id"]))
      |> Enum.reject(&(&1["user"] == user))

    im ++ mpim
  end

  defp thread_candidates(matches, user) do
    matches
    |> Enum.filter(&is_binary(slack_thread(&1)))
    |> Enum.uniq_by(&{get_in(&1, ["channel", "id"]), slack_thread(&1)})
    |> Enum.reject(&(&1["user"] == user))
  end

  # Latest timestamp the member spoke in each Slack thread, 1:1 DM, or top-level
  # group DM, built from the member's own sent messages and thread history so
  # already-answered mentions, DMs, and threads are never resurfaced as awaiting
  # action. Group DM (`is_mpim`) channel-level messages are tracked separately so
  # unrelated chatter in a group DM does not suppress an unanswered `@mention`.
  defp own_reply_index(messages, user) do
    Enum.reduce(messages, %{threads: %{}, ims: %{}, mpims: %{}}, fn message, acc ->
      channel_id = get_in(message, ["channel", "id"])
      ts = message["ts"]

      if message["user"] == user and is_binary(channel_id) and is_binary(ts) do
        thread = slack_thread(message)

        acc =
          if is_binary(thread),
            do: put_latest_ts(acc, :threads, {channel_id, thread}, ts),
            else: acc

        cond do
          get_in(message, ["channel", "is_im"]) == true ->
            put_latest_ts(acc, :ims, channel_id, ts)

          get_in(message, ["channel", "is_mpim"]) == true and is_nil(thread) ->
            put_latest_ts(acc, :mpims, channel_id, ts)

          true ->
            acc
        end
      else
        acc
      end
    end)
  end

  defp put_latest_ts(acc, bucket, key, ts) do
    update_in(acc, [bucket, key], fn
      nil -> ts
      existing -> if ts_after?(ts, existing), do: ts, else: existing
    end)
  end

  defp already_replied?(message, %{threads: threads, ims: ims, mpims: mpims}, opts \\ []) do
    channel_id = get_in(message, ["channel", "id"])
    ts = message["ts"]

    if is_binary(channel_id) and is_binary(ts) do
      thread = slack_thread(message)
      thread_key = {channel_id, thread || ts}

      replied_in_thread? =
        case Map.get(threads, thread_key) do
          own_ts when is_binary(own_ts) -> ts_after?(own_ts, ts)
          _ -> false
        end

      replied_in_im? =
        get_in(message, ["channel", "is_im"]) == true and
          case Map.get(ims, channel_id) do
            own_ts when is_binary(own_ts) -> ts_after?(own_ts, ts)
            _ -> false
          end

      replied_in_mpim? =
        Keyword.get(opts, :match_mpim_channel, false) and
          get_in(message, ["channel", "is_mpim"]) == true and
          is_nil(thread) and
          case Map.get(mpims, channel_id) do
            own_ts when is_binary(own_ts) -> ts_after?(own_ts, ts)
            _ -> false
          end

      replied_in_thread? or replied_in_im? or replied_in_mpim?
    else
      false
    end
  end

  # Search can return a channel name without visibility. Use the existing name
  # lookup budget for missing metadata on the daily portrait read.
  defp verify_portrait_channels(request, messages) do
    info =
      messages
      |> Enum.map(&incomplete_channel_id/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.take(@named_most)
      |> RecommendationMemberRead.map(
        fn id ->
          case channel_info(request, id) do
            {:ok, %{"ok" => true, "channel" => %{"id" => ^id} = channel}} -> {id, channel}
            _ -> nil
          end
        end,
        3
      )
      |> Enum.reject(&is_nil/1)
      |> Map.new()

    Enum.map(messages, fn message ->
      case info[incomplete_channel_id(message)] do
        nil -> message
        channel -> Map.put(message, "channel", channel)
      end
    end)
  end

  defp incomplete_channel_id(%{"channel" => %{"id" => "C" <> _ = id} = channel}) do
    if not dm_or_mpim?(channel) and channel["is_group"] != true and
         channel["is_private"] in [nil, false] and channel["is_channel"] in [nil, true] and
         (is_nil(channel["is_private"]) or is_nil(channel["is_channel"]) or
            not SlackLocalMirror.valid_channel_name?(id, channel["name"])),
       do: id
  end

  defp incomplete_channel_id(_), do: nil

  defp public_message?(%{"channel" => %{"id" => id} = channel, "ts" => ts} = message) do
    with nil <- message["bot_id"],
         false <- message["subtype"] == "bot_message",
         {:ok, _, :public} <-
           SlackLocalMirror.classify_channel_info(
             id,
             {:ok, %{"ok" => true, "channel" => channel}}
           ),
         {:ok, %{channel: ^id, message_ts: ^ts}} when is_binary(ts) <-
           Comma.ProviderDisplay.parse_slack_permalink(message["permalink"],
             require_slack_host: true
           ) do
      true
    else
      _ -> false
    end
  end

  defp public_message?(_), do: false

  # The thread a message belongs to; with replies, also the one it starts.
  defp own_thread(message, false), do: slack_thread(message)
  defp own_thread(message, true), do: slack_thread(message) || message["ts"]

  # The thread's start, and with replies its first messages.
  defp thread_read(request, {channel, thread}, replies?, tenant_id, team) do
    url =
      SlackWebAPI.url("conversations.replies", %{
        "channel" => channel,
        "ts" => thread,
        "limit" => if(replies?, do: 15, else: 1)
      })

    case local_or_slack_get(request, tenant_id, team, url, max_bytes: 200_000) do
      {:ok, %{"ok" => true, "messages" => [%{"text" => text} | _] = messages}}
      when is_binary(text) ->
        {:ok, {channel, thread}, Enum.filter(messages, &is_binary(&1["text"]))}

      _ ->
        :error
    end
  end

  defp local_or_slack_get(request, tenant_id, team, url, opts) do
    case SlackLocalMirror.fetch_url(tenant_id, team, url) do
      {:ok, body} -> {:ok, body}
      :miss -> request.("GET", url, opts)
    end
  end

  # The thread's messages after `ts`, from the member (`you`) or anyone else.
  defp later(nil, _ts, _user), do: nil

  defp later(messages, ts, user) do
    messages
    |> Enum.filter(&ts_after?(&1["ts"], ts))
    |> Enum.take(@own_replies)
    |> Enum.map(
      &%{
        "from" => if(&1["user"] == user and is_nil(&1["bot_id"]), do: "you", else: "other"),
        "text" => String.slice(&1["text"], 0, @reply_chars)
      }
    )
  end

  defp ts_after?(a, b) when is_binary(a) and is_binary(b) do
    case {Float.parse(a), Float.parse(b)} do
      {{x, _}, {y, _}} -> x > y
      _ -> false
    end
  end

  defp ts_after?(_a, _b), do: false

  defp target_searches(request, targets, now, since, tenant_id, team, user) do
    channels = Enum.take(targets["channels"] || [], 8)
    terms = targets["terms"] || []

    {local_hits, fallback_queries} =
      Enum.reduce(channels, {[], []}, fn name, {hits, queries} ->
        case SlackLocalMirror.fetch_target_search(
               tenant_id,
               team,
               user,
               name,
               since,
               limit: @target_count
             ) do
          {:ok, matches} ->
            {[matches | hits], queries}

          :miss ->
            {hits, ["in:##{name} after:#{since}" | queries]}
        end
      end)

    misses = fallback_queries |> Enum.reverse() |> Enum.take(8 - min(2, length(terms)))
    slots = 8 - length(misses)

    offset =
      if length(terms) > slots, do: rem(div(DateTime.to_unix(now), 900), length(terms)), else: 0

    {before, after_offset} = Enum.split(terms, offset)
    selected = Enum.take(after_offset ++ before, slots)
    queries = misses ++ Enum.map(selected, &~s("#{&1}" -is:dm -is:mpim after:#{since}))

    local =
      local_hits
      |> Enum.reverse()
      |> Enum.map(&{:channel, &1})

    case slack_searches(request, Enum.map(queries, &{&1, @target_count})) do
      {:ok, remote, failures} ->
        {channels, hits} = Enum.split(remote, length(misses))

        work =
          Enum.zip_with(hits, selected, fn matches, term ->
            Enum.filter(matches, fn m ->
              not dm_or_mpim?(m["channel"]) and not match?(%{"id" => "D" <> _}, m["channel"]) and
                Comma.ProactiveText.term_in_text?(term, m["text"])
            end)
          end)

        Enum.each(channels ++ work, &SlackLocalMirror.register_channels(team, user, &1))

        tagged =
          local ++
            Enum.map(channels, &{:channel, &1}) ++
            Enum.map(work, &{:term, &1})

        {:ok, tagged, failures}

      {:error, reason} ->
        {:ok, local, [reason]}
    end
  end

  @per_target_links 2

  defp targeted(results, request, user, joined, own_activity, terms, team) do
    target_candidates =
      Enum.map(results, fn {kind, matches} ->
        candidates =
          matches
          |> Enum.uniq_by(&{get_in(&1, ["channel", "id"]), slack_thread(&1) || &1["ts"]})
          |> Enum.reject(&(&1["user"] == user))
          |> Enum.reject(fn match ->
            channel_id = get_in(match, ["channel", "id"])
            thread_id = slack_thread(match) || match["ts"]

            MapSet.member?(joined, {channel_id, thread_id}) or
              already_replied?(match, own_activity)
          end)

        {kind, candidates}
      end)

    channel_candidates = Enum.map(target_candidates, &elem(&1, 1))
    bot_ids = resolve_targeted_mention_bots(request, team, user, channel_candidates, terms)

    {priority_lists, link_lists} =
      target_candidates
      |> Enum.map(fn {kind, candidates} ->
        priority =
          candidates
          |> Enum.filter(fn match ->
            text = match["text"] || ""

            bot?(match) or mentions_term?(text, terms) or
              (Regex.match?(@asks, text) and
                 not addressed_to_others_only?(text, user, team, bot_ids))
          end)
          |> Enum.take(@per_target)

        link_only =
          if kind == :channel do
            remaining = max(@per_target - length(priority), 0)
            priority_keys = MapSet.new(priority, &{get_in(&1, ["channel", "id"]), &1["ts"]})

            candidates
            |> Enum.reject(
              &MapSet.member?(priority_keys, {get_in(&1, ["channel", "id"]), &1["ts"]})
            )
            |> Enum.reject(&addressed_to_others_only?(&1["text"] || "", user, team, bot_ids))
            |> Enum.filter(&has_external_url?(&1["text"] || ""))
            |> Enum.take(min(@per_target_links, remaining))
          else
            []
          end

        {Enum.map(priority, &format_targeted_match/1),
         Enum.map(link_only, &format_targeted_match/1)}
      end)
      |> Enum.unzip()

    (interleave(priority_lists) ++ interleave(link_lists))
    |> Enum.uniq_by(& &1["permalink"])
  end

  defp format_targeted_match(match) do
    match
    |> Map.update("text", "", &String.slice(&1, 0, @target_bytes))
    |> Map.put("memberRelation", "posted_where_your_work_is")
  end

  defp resolve_targeted_mention_bots(request, team, user, channel_candidates, terms) do
    ids =
      channel_candidates
      |> List.flatten()
      |> Enum.flat_map(fn match ->
        text = match["text"] || ""

        if not bot?(match) and not mentions_term?(text, terms) and
             (Regex.match?(@asks, text) or has_external_url?(text)) and
             not Comma.ProviderDisplay.slack_broadcast?(text) do
          mentioned =
            text
            |> Comma.ProviderDisplay.slack_user_mentions()
            |> Enum.map(&elem(&1, 0))

          if mentioned != [] and user not in mentioned, do: mentioned, else: []
        else
          []
        end
      end)
      |> Enum.uniq()

    {cached_bots, misses} =
      Enum.reduce(ids, {MapSet.new(), []}, fn id, {bots, missing} ->
        case SlackLocalMirror.cached_user_profile(team, id) do
          {:ok, %{"is_bot" => true}} -> {MapSet.put(bots, id), missing}
          {:ok, _profile} -> {bots, missing}
          :not_found -> {bots, missing}
          :miss -> {bots, [id | missing]}
        end
      end)

    fetched_bots =
      misses
      |> Enum.reverse()
      |> Enum.take(@named_most)
      |> RecommendationMemberRead.map(
        fn id ->
          {id, SlackLocalMirror.user_profile(team, id, fn -> fetch_user_profile(request, id) end)}
        end,
        3
      )
      |> Enum.reduce(MapSet.new(), fn
        {id, %{"is_bot" => true}}, acc -> MapSet.put(acc, id)
        _other, acc -> acc
      end)

    MapSet.union(cached_bots, fetched_bots)
  end

  defp addressed_to_others_only?(text, user, team, bot_ids) when is_binary(text) do
    ids =
      text
      |> Comma.ProviderDisplay.slack_user_mentions()
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&(MapSet.member?(bot_ids, &1) or cached_bot_user?(team, &1)))

    ids != [] and user not in ids and not Comma.ProviderDisplay.slack_broadcast?(text)
  end

  defp cached_bot_user?(team, id) do
    case SlackLocalMirror.cached_user_profile(team, id) do
      {:ok, %{"is_bot" => true}} -> true
      _ -> false
    end
  end

  defp mentions_term?(_text, []), do: false

  defp mentions_term?(text, terms) when is_binary(text) and is_list(terms) do
    down = String.downcase(text)
    Enum.any?(terms, &Comma.ProactiveText.term_in_text?(&1, text, down))
  end

  defp mentions_term?(_text, _terms), do: false

  defp has_external_url?(text) when is_binary(text) do
    CommaWeb.ProactiveEvidence.external_urls(text) != []
  end

  # Slack writes a mention as the person's ID. The quote names them as
  # `<@U…|name>`, at most #{@named_most} uncached people per read; a person
  # whose name cannot be read stays an ID. Also records bot/app user IDs from
  # the same `users.info` payload so downstream audience guards distinguish
  # `@bot` mentions from mentions of other humans.
  defp mention_users(request, team, matches) do
    sender_ids =
      matches
      |> Enum.flat_map(fn item ->
        uid = item["user"]

        if is_binary(uid) and Regex.match?(~r/^[UW][A-Z0-9]+$/, uid),
          do: [uid],
          else: []
      end)
      |> Enum.uniq()

    sender_set = MapSet.new(sender_ids)

    mention_and_neighbor_ids =
      matches
      |> Enum.flat_map(fn item ->
        texts = [item["text"] | neighbor_texts(item)]

        mentioned =
          texts
          |> Enum.flat_map(&Regex.scan(@mention, &1 || "", capture: :all_but_first))
          |> List.flatten()

        neighbor_users =
          for key <- ~w(previous_2 previous next next_2),
              %{"user" => uid} <- [item[key]],
              is_binary(uid) and Regex.match?(~r/^[UW][A-Z0-9]+$/, uid),
              do: uid

        mentioned ++ neighbor_users
      end)

    ids = Enum.uniq(sender_ids ++ mention_and_neighbor_ids)

    {cached_names, cached_bots, cached_avatars, misses} =
      Enum.reduce(ids, {%{}, MapSet.new(), %{}, []}, fn id, {hits, bots, avatars, missing} ->
        case SlackLocalMirror.cached_user_profile(team, id) do
          {:ok, %{"name" => name} = profile} ->
            clean = clean_mention_name(name)
            hits = if is_binary(clean), do: Map.put(hits, id, clean), else: hits
            bots = if profile["is_bot"] == true, do: MapSet.put(bots, id), else: bots

            avatars =
              if is_binary(profile["avatar_url"]) and profile["avatar_url"] != "",
                do: Map.put(avatars, id, profile["avatar_url"]),
                else: avatars

            {hits, bots, avatars, missing}

          :not_found ->
            {hits, bots, avatars, missing}

          :miss ->
            if MapSet.member?(sender_set, id) do
              {hits, bots, avatars, [id | missing]}
            else
              case SlackLocalMirror.cached_user_name(team, id) do
                {:ok, name} ->
                  clean = clean_mention_name(name)
                  hits = if is_binary(clean), do: Map.put(hits, id, clean), else: hits
                  {hits, bots, avatars, missing}

                :miss ->
                  {hits, bots, avatars, [id | missing]}
              end
            end
        end
      end)

    {fetched_names, fetched_bots, fetched_avatars} =
      misses
      |> Enum.reverse()
      |> Enum.take(@named_most)
      |> RecommendationMemberRead.map(
        fn id ->
          {id, SlackLocalMirror.user_profile(team, id, fn -> fetch_user_profile(request, id) end)}
        end,
        3
      )
      |> Enum.reduce({%{}, MapSet.new(), %{}}, fn
        {id, %{"name" => name} = profile}, {n_acc, b_acc, a_acc} ->
          clean = clean_mention_name(name)
          n_acc = if is_binary(clean), do: Map.put(n_acc, id, clean), else: n_acc
          b_acc = if profile["is_bot"] == true, do: MapSet.put(b_acc, id), else: b_acc

          a_acc =
            if is_binary(profile["avatar_url"]) and profile["avatar_url"] != "",
              do: Map.put(a_acc, id, profile["avatar_url"]),
              else: a_acc

          {n_acc, b_acc, a_acc}

        _other, acc ->
          acc
      end)

    {
      Map.merge(cached_names, fetched_names),
      MapSet.union(cached_bots, fetched_bots),
      Map.merge(cached_avatars, fetched_avatars)
    }
  end

  defp item_bot_user_ids(item, neighbors, bot_ids) do
    if MapSet.size(bot_ids) == 0 do
      []
    else
      texts =
        [
          item["text"]
          | for({_k, %{"text" => text}} <- neighbors, is_binary(text), do: text)
        ]

      ids =
        (texts
         |> Enum.flat_map(&Regex.scan(@mention, &1 || "", capture: :all_but_first))
         |> List.flatten()) ++
          for({_k, %{"user" => uid}} <- neighbors, is_binary(uid), do: uid)

      ids
      |> Enum.uniq()
      |> Enum.filter(&MapSet.member?(bot_ids, &1))
      |> Enum.sort()
    end
  end

  defp fetch_user_profile(request, user) do
    request.("GET", SlackWebAPI.url("users.info", %{"user" => user}), max_bytes: 200_000)
    |> SlackLocalMirror.classify_user_info()
  end

  defp clean_mention_name(name) when is_binary(name) do
    clean = name |> String.replace(~r/[<>|\s]+/u, " ") |> String.trim()
    if clean != "", do: clean
  end

  defp clean_mention_name(_), do: nil

  defp neighbor_texts(item) do
    for key <- ~w(previous_2 previous next next_2),
        %{"text" => text} <- [item[key]],
        is_binary(text),
        do: text
  end

  defp item_user_names(item, neighbors, names) do
    texts =
      [
        item["text"]
        | for({_k, %{"text" => text}} <- neighbors, is_binary(text), do: text)
      ]

    ids =
      (texts
       |> Enum.flat_map(&Regex.scan(@mention, &1 || "", capture: :all_but_first))
       |> List.flatten()) ++
        for({_k, %{"user" => uid}} <- neighbors, is_binary(uid), do: uid)

    ids
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn id, acc ->
      case names[id] do
        name when is_binary(name) and name != "" -> Map.put(acc, id, name)
        _ -> acc
      end
    end)
  end

  defp item_channel_names(item, neighbors, c_names) do
    texts =
      [
        item["text"]
        | for({_k, %{"text" => text}} <- neighbors, is_binary(text), do: text)
      ]

    ids =
      for text <- texts,
          match <- Regex.scan(@channel_mention, text || ""),
          id = Enum.at(match, 1),
          is_binary(id),
          do: id

    ids
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn id, acc ->
      case c_names[id] do
        name when is_binary(name) and name != "" -> Map.put(acc, id, name)
        _ -> acc
      end
    end)
  end

  defp named(text, names, channel_names) do
    text
    |> then(fn body ->
      Regex.replace(@mention, body, fn mention, user ->
        case names[user] do
          name when is_binary(name) -> "<@#{user}|#{name}>"
          _ -> mention
        end
      end)
    end)
    |> then(fn body ->
      Regex.replace(@channel_mention, body, fn mention, channel_id, label ->
        format_channel_mention(mention, channel_id, label, channel_names)
      end)
    end)
  end

  defp format_channel_mention(mention, channel_id, label, channel_names) do
    cond do
      SlackLocalMirror.valid_channel_name?(channel_id, label) ->
        mention

      is_binary(channel_names[channel_id]) ->
        clean =
          channel_names[channel_id]
          |> String.replace(~r/[<>|\s]+/u, " ")
          |> String.trim()

        if clean != "", do: "<##{channel_id}|#{clean}>", else: mention

      true ->
        mention
    end
  end

  defp channel_names(request, team, user, matches) do
    ids =
      matches
      |> Enum.flat_map(fn item ->
        match_ids =
          case match_channel_id_needing_lookup(item) do
            id when is_binary(id) -> [id]
            _ -> []
          end

        text_ids =
          for text <- [item["text"] | neighbor_texts(item)],
              match <- Regex.scan(@channel_mention, text || ""),
              id = Enum.at(match, 1),
              label = Enum.at(match, 2),
              is_binary(id) and not SlackLocalMirror.valid_channel_name?(id, label),
              do: id

        match_ids ++ text_ids
      end)
      |> Enum.uniq()

    {cached, misses} =
      Enum.reduce(ids, {%{}, []}, fn id, {hits, missing} ->
        case SlackLocalMirror.cached_channel_name(team, user, id) do
          {:ok, name} -> {Map.put(hits, id, name), missing}
          :not_found -> {hits, missing}
          :miss -> {hits, [id | missing]}
        end
      end)

    fetched =
      misses
      |> Enum.reverse()
      |> Enum.take(@named_most)
      |> RecommendationMemberRead.map(
        fn id ->
          {id,
           SlackLocalMirror.channel_name(team, user, id, fn ->
             fetch_channel_info(request, id)
           end)}
        end,
        3
      )
      |> Enum.reduce(%{}, fn
        {id, name}, acc when is_binary(name) and name != "" -> Map.put(acc, id, name)
        _other, acc -> acc
      end)

    Map.merge(cached, fetched)
  end

  defp fetch_channel_info(request, channel_id) do
    SlackLocalMirror.classify_channel_info(channel_id, channel_info(request, channel_id))
  end

  defp channel_info(request, channel_id) do
    request.(
      "GET",
      SlackWebAPI.url("conversations.info", %{"channel" => channel_id}),
      max_bytes: 200_000
    )
  end

  defp match_channel_id_needing_lookup(item) do
    channel = item["channel"]

    if dm_or_mpim?(channel) do
      nil
    else
      channel_id =
        case get_in(item, ["channel", "id"]) || permalink_channel_id(item["permalink"]) do
          id when is_binary(id) -> if(String.starts_with?(id, ["C", "G"]), do: id)
          _ -> nil
        end

      if is_binary(channel_id) and
           not SlackLocalMirror.valid_channel_name?(channel_id, get_in(item, ["channel", "name"])) do
        channel_id
      end
    end
  end

  defp resolved_channel_name(item, channel_names) do
    channel = item["channel"]

    if dm_or_mpim?(channel) do
      nil
    else
      channel_id = get_in(item, ["channel", "id"]) || permalink_channel_id(item["permalink"])
      raw_name = get_in(item, ["channel", "name"])

      cond do
        SlackLocalMirror.valid_channel_name?(channel_id, raw_name) ->
          String.trim(raw_name)

        is_binary(channel_id) ->
          channel_names[channel_id]

        true ->
          nil
      end
    end
  end

  defp dm_or_mpim?(%{} = channel), do: channel["is_im"] == true or channel["is_mpim"] == true
  defp dm_or_mpim?(_other), do: false

  defp permalink_channel_id(permalink) when is_binary(permalink) do
    case Regex.run(@permalink_channel, permalink) do
      [_, channel_id] -> channel_id
      _ -> nil
    end
  end

  defp permalink_channel_id(_permalink), do: nil

  defp bot?(match),
    do: is_nil(match["user"]) or is_binary(match["bot_id"]) or match["subtype"] == "bot_message"

  defp verify_subject(_user, _team, nil), do: :ok

  defp verify_subject(user, team, expected) do
    if expected == %{"provider_user_id" => user, "provider_workspace_id" => team},
      do: :ok,
      else: {:error, :member_source_identity_mismatch}
  end

  # Runs the 3 core relationship searches together with a best-effort single-page
  # query of the member's own messages (most recent 100 within the 7-day window)
  # so already-replied mentions and 1:1 DMs are suppressed without adding warnings
  # if the auxiliary query fails. Replies posted as the workspace bot or beyond
  # the 100-message window rely on the member's client-side `handled` marker.
  defp slack_read_searches(request, user, after_date) do
    queries = [
      {"<@#{user}> after:#{after_date}", 40, @max_search_pages,
       &(length(mention_candidates(&1, user)) >= @mentions_limit)},
      {"to:me after:#{after_date}", 100, @max_search_pages,
       &(length(direct_candidates(&1, user)) >= @direct_limit)},
      {"is:thread with:<@#{user}> after:#{after_date}", 100, @max_search_pages,
       &(length(thread_candidates(&1, user)) >= @threads_limit)},
      {"from:<@#{user}> after:#{after_date}", 100, 1, fn _ -> true end}
    ]

    [mentions_res, direct_res, threads_res, own_res] =
      RecommendationMemberRead.map(queries, &slack_search(request, &1), 4)

    core = [mentions_res, direct_res, threads_res]

    case for {:error, reason} <- core, do: reason do
      failures when length(failures) == length(core) ->
        {:error, hd(failures)}

      failures ->
        matches =
          Enum.map(core ++ [own_res], fn
            {:ok, list} -> list
            {:error, _} -> []
          end)

        {:ok, matches, failures}
    end
  end

  # Runs searches in parallel; one failing search leaves
  # the others readable; the source fails only when none can be read.
  defp slack_searches(_, []), do: {:ok, [], []}

  defp slack_searches(request, queries) do
    results = RecommendationMemberRead.map(queries, &slack_search(request, &1), 3)

    case for {:error, reason} <- results, do: reason do
      failures when length(failures) == length(results) ->
        {:error, hd(failures)}

      failures ->
        matches =
          Enum.map(results, fn
            {:ok, matches} -> matches
            {:error, _} -> []
          end)

        {:ok, matches, failures}
    end
  end

  defp slack_search(request, {query, count}),
    do: slack_search_pages(request, query, count, 1, 1, fn _ -> true end, [])

  defp slack_search(request, {query, count, max_pages, done?}),
    do: slack_search_pages(request, query, count, 1, max_pages, done?, [])

  defp slack_search_pages(request, query, count, page, max_pages, done?, acc) do
    case request.(
           "GET",
           SlackWebAPI.url("search.messages", %{
             "query" => query,
             "count" => count,
             "page" => page,
             "sort" => "timestamp",
             "sort_dir" => "desc",
             "highlight" => false
           }),
           max_bytes: 1_500_000
         ) do
      {:ok, %{"ok" => true, "messages" => %{"matches" => matches} = body}}
      when is_list(matches) ->
        valid =
          Enum.flat_map(matches, fn
            %{"permalink" => permalink} = message when is_binary(permalink) ->
              cond do
                is_binary(message["text"]) ->
                  [message]

                Comma.ProviderDisplay.slack_attachment_placeholder(message) != "" ->
                  [Map.put(message, "text", "")]

                true ->
                  []
              end

            _ ->
              []
          end)

        merged = Enum.uniq_by(acc ++ valid, & &1["permalink"])
        pages = get_in(body, ["paging", "pages"])

        if page < max_pages and is_integer(pages) and pages > page and valid != [] and
             not done?.(merged) do
          slack_search_pages(request, query, count, page + 1, max_pages, done?, merged)
        else
          {:ok, merged}
        end

      # Slack reports method errors such as missing_scope with HTTP 200.
      {:ok, %{"ok" => false, "error" => code}} when is_binary(code) ->
        if page == 1,
          do: {:error, {:member_provider_error, String.slice(code, 0, 64)}},
          else: {:ok, acc}

      {:error, _} = error ->
        if page == 1, do: error, else: {:ok, acc}

      _ ->
        if page == 1, do: {:error, :invalid_provider_response}, else: {:ok, acc}
    end
  end

  # Slack permalinks name the parent message of a thread reply.
  defp slack_thread(%{"permalink" => permalink}) do
    case Regex.run(~r/[?&]thread_ts=([0-9.]+)/, permalink) do
      [_, thread] -> thread
      _ -> nil
    end
  end

  defp interleave(lists) do
    case Enum.reject(lists, &(&1 == [])) do
      [] ->
        []

      non_empty ->
        Enum.map(non_empty, &hd/1) ++ interleave(Enum.map(non_empty, &tl/1))
    end
  end

  defp normalize_match_text(item, user) when is_map(item) do
    bounded = bounded_message_text(item["text"], user)
    placeholder = Comma.ProviderDisplay.slack_attachment_placeholder(item)

    text =
      cond do
        placeholder == "" ->
          bounded

        String.trim(bounded) == "" ->
          placeholder

        String.contains?(bounded, placeholder) ->
          bounded

        true ->
          max_body = max(@message_chars - String.length(placeholder) - 1, 0)
          prefix = String.slice(bounded, 0, max_body) |> String.trim_trailing()
          if prefix == "", do: placeholder, else: prefix <> " " <> placeholder
      end

    Map.put(item, "text", text)
  end

  defp compact_neighbor(message) when is_map(message) do
    compact = Map.take(message, ~w(text ts user))
    raw_text = if is_binary(compact["text"]), do: compact["text"], else: ""

    if String.trim(raw_text) == "" do
      case Comma.ProviderDisplay.slack_attachment_placeholder(message) do
        "" -> compact
        placeholder -> Map.put(compact, "text", placeholder)
      end
    else
      compact
    end
  end

  defp compact_neighbor(_message), do: nil

  defp bounded_message_text(text, user) when is_binary(text) do
    if String.length(text) <= @message_chars do
      text
    else
      mention = "<@#{user}>"

      case :binary.match(text, mention) do
        {byte_idx, _len} ->
          prefix_before = binary_part(text, 0, byte_idx)
          char_idx = String.length(prefix_before)

          if char_idx < @message_chars - 200 do
            String.slice(text, 0, @message_chars)
          else
            line_start =
              case String.split(prefix_before, "\n") do
                parts when length(parts) > 1 ->
                  char_idx - String.length(List.last(parts))

                _ ->
                  max(char_idx - 80, 0)
              end

            head = String.slice(text, 0, @message_preamble_chars)
            tail_budget = @message_chars - String.length(head) - 3
            # The tail keeps the whole mention and does not repeat the head.
            mention_reserve = max(200, String.length(mention))
            max_before_mention = max(tail_budget - mention_reserve, 0)

            tail_start =
              if line_start < @message_preamble_chars or
                   char_idx - line_start > max_before_mention,
                 do: max(@message_preamble_chars, char_idx - min(80, max_before_mention)),
                 else: line_start

            head <> "\n…\n" <> String.slice(text, tail_start, tail_budget)
          end

        :nomatch ->
          String.slice(text, 0, @message_chars)
      end
    end
  end

  defp bounded_message_text(_text, _user), do: ""
end
