defmodule SalixIM.DailyBriefSource do
  @moduledoc """
  Read-only Slack source for the BFT daily brief.

  Only public, non-shared, unarchived channels that the connect's bot belongs
  to are readable. Message text comes from the Salix Slack mirror; this module
  never reads Slack history, mutates Slack, or returns a credential. Every
  read checks the active connect and the channel's current audience first.
  """

  alias SalixIM.Provider.Slack.API, as: SlackAPI
  alias SalixIM.Provider.Slack.Permalink, as: SlackPermalink
  alias SalixIM.ProviderConnects
  alias SalixIM.SlackMessageMirror
  alias SalixIM.Triage.ClickHouseReader
  alias SalixStore.SlackMirrorBackfillLedger

  @channel_page_limit 200
  @max_channel_pages 10
  @max_members 50
  @max_window_limit 200
  @max_member_threads 500
  @max_emails 50
  @max_concurrency 8
  @task_timeout_ms 15_000
  @cache_table :salix_daily_brief_source_cache
  @channel_ttl_ms 300_000
  @user_name_ttl_ms 3_600_000
  @cache_max_entries 2_048

  @type error ::
          :invalid_request
          | :source_unavailable
          | :source_authority_unavailable
          | :channel_ineligible
          | {:rate_limited, pos_integer()}

  @doc """
  The bot's readable channels, and for each listed member the public channels
  the member is in that the bot is not (the coverage gap).
  """
  @spec channels(map()) :: {:ok, map()} | {:error, error()}
  def channels(%{member_slack_ids: member_ids} = request)
      when is_list(member_ids) and length(member_ids) <= @max_members do
    with {:ok, connect} <- fetch_connect(request) do
      token = SlackAPI.installation(connect)

      with {:ok, bot_channels, bot_complete?} <- list_channels(token, []) do
        # users.conversations lists only the bot's own channels and omits is_member.
        readable = Enum.filter(bot_channels, &public_unshared?/1)
        readable_ids = MapSet.new(readable, & &1["id"])

        Enum.each(bot_channels, fn ch ->
          if is_binary(ch["id"]) do
            status = if MapSet.member?(readable_ids, ch["id"]), do: :readable, else: :ineligible
            cache_put(channel_cache_key(connect, ch["id"]), status, @channel_ttl_ms)
          end
        end)

        gaps =
          Map.new(member_ids, fn member_id ->
            case member_channels(token, member_id) do
              {:ok, channels, complete?} ->
                missing =
                  channels
                  |> Enum.filter(&public_unshared?/1)
                  |> Enum.reject(&MapSet.member?(readable_ids, &1["id"]))
                  |> Enum.map(&channel_view/1)

                {member_id, %{channels: missing, complete?: complete?}}

              {:error, _reason} ->
                {member_id, %{channels: [], complete?: false}}
            end
          end)

        {:ok,
         %{
           workspace_id: connect["workspace_id"],
           channels: Enum.map(readable, &channel_view/1),
           complete?: bot_complete?,
           gaps: gaps
         }}
      end
    end
  rescue
    error in SlackAPI.Error -> provider_error(error)
  end

  def channels(_request), do: {:error, :invalid_request}

  # One member's failure (a rate limit, a deactivated user) leaves that
  # member's gap unknown instead of failing every member.
  defp member_channels(token, member_id) do
    list_channels(token, user: member_id)
  rescue
    _error in SlackAPI.Error -> {:error, :unavailable}
  end

  @doc """
  One page of a channel's current messages in `[after_us, before_us)`, oldest
  first, threads included. Edited messages carry their current text; deleted
  messages are absent.
  """
  @spec read_window(map()) :: {:ok, map()} | {:error, error()}
  def read_window(
        %{channel_id: channel_id, after_us: after_us, before_us: before_us, limit: limit} =
          request
      )
      when is_binary(channel_id) and is_integer(after_us) and is_integer(before_us) and
             after_us >= 0 and before_us > after_us and is_integer(limit) and
             limit in 1..@max_window_limit do
    with {:ok, connect} <- fetch_connect(request),
         :ok <- channel_readable(connect, channel_id),
         scope = scope(connect),
         :ok <- archive_covers(Map.put(scope, "channel_id", channel_id), after_us),
         {:ok, page} <-
           search(
             scope,
             [
               channel_id: channel_id,
               after_us: after_us,
               after_date: date(after_us),
               before_us: before_us,
               before_date: date(before_us + 86_400_000_000),
               sort_dir: :asc,
               limit: limit
             ] ++ cursor_opts(request[:cursor])
           ) do
      Enum.each(page.messages, &seed_message_user_name(connect, &1))

      {:ok,
       %{
         messages: Enum.map(page.messages, &message_view/1),
         next_cursor: cursor_view(page.next_cursor),
         has_more?: page.has_more?
       }}
    end
  rescue
    error in SlackAPI.Error -> provider_error(error)
  end

  def read_window(_request), do: {:error, :invalid_request}

  @doc """
  The current state of named messages in one readable channel, at most 200,
  oldest first. Deleted and unknown messages are absent. The daily brief's
  shared scan names them, so a member's pass reads only its own messages.
  """
  @spec messages(map()) :: {:ok, map()} | {:error, error()}
  def messages(%{channel_id: channel_id, ts: ts} = request)
      when is_binary(channel_id) and is_list(ts) and length(ts) in 1..@max_window_limit do
    with {:ok, keys} <- ts_keys(ts),
         {:ok, connect} <- fetch_connect(request),
         :ok <- channel_readable(connect, channel_id),
         {:ok, rows} <-
           latest_states(Map.put(scope(connect), "channel_id", channel_id), keys) do
      live_rows =
        rows
        |> Map.values()
        |> Enum.reject(&(&1["deleted"] == true))
        |> Enum.sort_by(& &1["message_ts_us"])

      Enum.each(live_rows, &seed_row_user_name(connect, &1))

      {:ok,
       %{
         messages: Enum.map(live_rows, &row_view/1)
       }}
    end
  rescue
    error in SlackAPI.Error -> provider_error(error)
  end

  def messages(_request), do: {:error, :invalid_request}

  @doc """
  Of the `threads` the caller read in this run's readable channels (channel
  and thread ts, at most 500), the ones the member wrote in: the root or a
  reply. One bounded read, whatever the member's history; no text returns.
  """
  @spec member_threads(map()) :: {:ok, map()} | {:error, error()}
  def member_threads(%{slack_user_id: user_id, threads: threads} = request)
      when is_binary(user_id) and is_list(threads) and length(threads) <= @max_member_threads do
    pairs =
      for %{channel_id: channel, thread_ts: ts} <- threads,
          is_binary(channel) and is_binary(ts),
          uniq: true,
          do: {channel, ts}

    with {:ok, connect} <- fetch_connect(request),
         {:ok, wrote} <- thread_participation(scope(connect), user_id, pairs) do
      {:ok,
       %{
         threads: for({channel, ts} <- wrote, do: %{channel_id: channel, thread_ts: ts}),
         complete?: true
       }}
    end
  end

  def member_threads(_request), do: {:error, :invalid_request}

  @doc """
  How many messages each member (at most 500) wrote in each of the caller's
  readable channels (at most 2000) since `after_us`: `%{user_id => [%{channel_id,
  count}]}`, most first. Counts only; no text returns.
  """
  @spec active_channels(map()) :: {:ok, map()} | {:error, error()}
  def active_channels(
        %{slack_user_ids: user_ids, channel_ids: channel_ids, after_us: after_us} = request
      )
      when is_list(user_ids) and length(user_ids) <= 500 and is_list(channel_ids) and
             length(channel_ids) <= 2_000 and is_integer(after_us) and after_us >= 0 do
    with {:ok, connect} <- fetch_connect(request),
         {:ok, rows} <- actor_channel_counts(scope(connect), user_ids, channel_ids, after_us) do
      {:ok,
       rows
       |> Enum.group_by(&elem(&1, 1), fn {channel, _user, n} ->
         %{channel_id: channel, count: n}
       end)
       |> Map.new(fn {user, counts} -> {user, Enum.sort_by(counts, &(-&1.count))} end)}
    end
  end

  def active_channels(_request), do: {:error, :invalid_request}

  @doc """
  Resolves BFT emails to Slack members of the connect's workspace. Deleted,
  bot, and guest users are not returned.
  """
  @spec lookup_members(map()) :: {:ok, map()} | {:error, error()}
  def lookup_members(%{emails: emails} = request)
      when is_list(emails) and length(emails) <= @max_emails do
    with {:ok, connect} <- fetch_connect(request) do
      token = SlackAPI.installation(connect)

      {:ok,
       emails
       |> Enum.map(&normalize_email/1)
       |> Enum.uniq()
       |> Enum.reduce(%{}, fn email, acc ->
         case lookup(token, connect, email) do
           {:ok, member} -> Map.put(acc, email, member)
           :error -> acc
         end
       end)}
    end
  rescue
    error in SlackAPI.Error -> provider_error(error)
  end

  def lookup_members(_request), do: {:error, :invalid_request}

  @doc """
  The names Slack shows for users of the connect's workspace, by user id. At
  most 200; a user Slack cannot read is left out.
  """
  @spec user_names(map()) :: {:ok, %{String.t() => String.t()}} | {:error, error()}
  def user_names(%{user_ids: ids} = request) when is_list(ids) and length(ids) <= 200 do
    with {:ok, connect} <- fetch_connect(request) do
      valid_ids =
        for id <- Enum.uniq(ids),
            is_binary(id) and Regex.match?(~r/^[UW][A-Z0-9]{2,32}$/, id),
            do: id

      {hits, misses} =
        Enum.reduce(valid_ids, {%{}, []}, fn id, {hits, misses} ->
          case cache_get(user_name_cache_key(connect, id)) do
            {:ok, name} when is_binary(name) -> {Map.put(hits, id, name), misses}
            _ -> {hits, [id | misses]}
          end
        end)

      fetched =
        case Enum.reverse(misses) do
          [] ->
            %{}

          missing_ids ->
            missing_ids
            |> SystemsClock.async_stream(
              fn id ->
                profile = SalixIM.ProviderHTTP.slack_api_user_profile(connect, id)
                # A bot, or a person who set none, has a blank display name.
                name =
                  present(profile["user_display_name"]) || present(profile["user_real_name"])

                if name do
                  seed_user_name(connect, id, name)
                  {id, name}
                end
              end,
              max_concurrency: @max_concurrency,
              timeout: @task_timeout_ms,
              on_timeout: :kill_task
            )
            |> Enum.reduce(%{}, fn
              {:ok, {id, name}}, acc -> Map.put(acc, id, name)
              _other, acc -> acc
            end)
        end

      {:ok, Map.merge(hits, fetched)}
    end
  end

  def user_names(_request), do: {:error, :invalid_request}

  @doc "Permalinks for messages in readable channels, from the bot. At most 50."
  @spec permalinks(map()) :: {:ok, map()} | {:error, error()}
  def permalinks(%{messages: messages} = request)
      when is_list(messages) and length(messages) <= 50 do
    with {:ok, connect} <- fetch_connect(request) do
      token = SlackAPI.installation(connect)

      readable =
        messages
        |> Enum.map(& &1.channel_id)
        |> Enum.uniq()
        |> readable_channel_set(connect)

      eligible = Enum.filter(messages, &MapSet.member?(readable, &1.channel_id))

      if eligible == [] do
        {:ok, %{}}
      else
        base_url = workspace_base_url(connect, token)

        {local, fallback} =
          Enum.reduce(eligible, {%{}, []}, fn msg, {local, fallback} ->
            case local_permalink(base_url, msg.channel_id, msg.ts, msg[:thread_ts]) do
              url when is_binary(url) ->
                {Map.put(local, {msg.channel_id, msg.ts}, url), fallback}

              nil ->
                {local, [msg | fallback]}
            end
          end)

        fetched =
          case Enum.reverse(fallback) do
            [] ->
              %{}

            remaining ->
              remaining
              |> SystemsClock.async_stream(
                fn %{channel_id: channel_id, ts: ts} ->
                  case permalink(token, channel_id, ts) do
                    nil -> nil
                    url -> {{channel_id, ts}, url}
                  end
                end,
                max_concurrency: @max_concurrency,
                timeout: @task_timeout_ms,
                on_timeout: :kill_task
              )
              |> Enum.reduce(%{}, fn
                {:ok, {key, url}}, acc -> Map.put(acc, key, url)
                _other, acc -> acc
              end)
          end

        {:ok, Map.merge(local, fetched)}
      end
    end
  rescue
    error in SlackAPI.Error -> provider_error(error)
  end

  def permalinks(_request), do: {:error, :invalid_request}

  @doc false
  def permalink(token, channel_id, ts) do
    token
    |> SlackAPI.request_form("chat.getPermalink", channel: channel_id, message_ts: ts)
    |> Map.get("permalink")
  rescue
    _error in SlackAPI.Error -> nil
  end

  defp fetch_connect(%{tenant_id: tenant_id, group_id: group_id, connect_id: connect_id})
       when is_binary(tenant_id) and is_binary(group_id) and is_binary(connect_id) do
    case ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack") do
      {:ok, %{"tenant_id" => ^tenant_id} = connect} -> {:ok, connect}
      {:ok, _other_tenant} -> {:error, :source_unavailable}
      {:error, :not_found} -> {:error, :source_unavailable}
      {:error, _reason} -> {:error, :source_authority_unavailable}
    end
  end

  defp fetch_connect(_request), do: {:error, :invalid_request}

  defp list_channels(token, opts) do
    Enum.reduce_while(1..@max_channel_pages, {[], nil}, fn page, {acc, cursor} ->
      result =
        SlackAPI.list_user_conversation_page(
          token,
          [
            limit: @channel_page_limit,
            cursor: cursor,
            types: ["public_channel"],
            exclude_archived: true
          ] ++ opts
        )

      acc = acc ++ result["channels"]

      cond do
        blank?(result["next_cursor"]) -> {:halt, {:ok, acc, true}}
        page == @max_channel_pages -> {:halt, {:ok, acc, false}}
        true -> {:cont, {acc, result["next_cursor"]}}
      end
    end)
  end

  @doc false
  # A public, non-shared channel the bot is in: the only kind a brief reads
  # or posts the team brief to.
  def channel_readable(connect, channel_id) do
    key = channel_cache_key(connect, channel_id)

    case cache_get(key) do
      {:ok, :readable} ->
        :ok

      {:ok, :ineligible} ->
        {:error, :channel_ineligible}

      :miss ->
        channel = SlackAPI.conversation_info(SlackAPI.installation(connect), channel_id)

        if channel["id"] == channel_id and readable?(channel) do
          cache_put(key, :readable, @channel_ttl_ms)
          :ok
        else
          cache_put(key, :ineligible, @channel_ttl_ms)
          {:error, :channel_ineligible}
        end
    end
  end

  defp readable_channel_set(channel_ids, connect) do
    {known, misses} =
      Enum.reduce(channel_ids, {MapSet.new(), []}, fn channel_id, {known, misses} ->
        case cache_get(channel_cache_key(connect, channel_id)) do
          {:ok, :readable} -> {MapSet.put(known, channel_id), misses}
          {:ok, :ineligible} -> {known, misses}
          :miss -> {known, [channel_id | misses]}
        end
      end)

    case Enum.reverse(misses) do
      [] ->
        known

      uncached ->
        uncached
        |> SystemsClock.async_stream(
          fn channel_id -> if channel_readable(connect, channel_id) == :ok, do: channel_id end,
          max_concurrency: @max_concurrency,
          timeout: @task_timeout_ms,
          on_timeout: :kill_task
        )
        |> Enum.reduce(known, fn
          {:ok, channel_id}, acc when is_binary(channel_id) -> MapSet.put(acc, channel_id)
          _other, acc -> acc
        end)
    end
  end

  defp workspace_base_url(connect, token),
    do: SlackPermalink.resolve_workspace_url(connect, token)

  defp local_permalink(base_url, channel_id, ts, thread_ts),
    do: SlackPermalink.build(base_url, channel_id, ts, thread_ts)

  defp readable?(channel), do: channel["is_member"] == true and public_unshared?(channel)

  defp public_unshared?(channel) do
    is_binary(channel["id"]) and channel["is_private"] != true and channel["is_archived"] != true and
      channel["is_im"] != true and channel["is_mpim"] != true and channel["is_shared"] != true and
      channel["is_ext_shared"] != true and channel["is_org_shared"] != true and
      channel["is_pending_ext_shared"] != true
  end

  defp archive_covers(scope, after_us) do
    with true <- SlackMessageMirror.enabled?(),
         {:ok, watermark} <- SlackMirrorBackfillLedger.watermark(scope),
         true <-
           watermark["exhausted"] == true or
             (is_integer(watermark["indexed_from_ts_us"]) and
                watermark["indexed_from_ts_us"] <= after_us) do
      :ok
    else
      _unavailable -> {:error, :source_unavailable}
    end
  end

  defp search(scope, opts) do
    reader = ClickHouseReader.impl()

    if is_atom(reader) and not is_nil(reader) and SystemsRuntime.Proc.ensure_loaded?(reader) and
         function_exported?(reader, :search, 2) do
      case reader.search(scope, opts) do
        {:ok, page} -> {:ok, page}
        {:error, _reason} -> {:error, :source_unavailable}
      end
    else
      {:error, :source_unavailable}
    end
  end

  defp actor_channel_counts(_scope, [], _channel_ids, _after_us), do: {:ok, []}
  defp actor_channel_counts(_scope, _user_ids, [], _after_us), do: {:ok, []}

  defp actor_channel_counts(scope, user_ids, channel_ids, after_us) do
    reader = ClickHouseReader.impl()

    if is_atom(reader) and not is_nil(reader) and SystemsRuntime.Proc.ensure_loaded?(reader) and
         function_exported?(reader, :actor_channel_counts, 4) do
      case reader.actor_channel_counts(scope, user_ids, channel_ids, after_us) do
        {:ok, rows} -> {:ok, rows}
        {:error, _reason} -> {:error, :source_unavailable}
      end
    else
      {:error, :source_unavailable}
    end
  end

  defp thread_participation(_scope, _user_id, []), do: {:ok, []}

  defp thread_participation(scope, user_id, pairs) do
    reader = ClickHouseReader.impl()

    if is_atom(reader) and not is_nil(reader) and SystemsRuntime.Proc.ensure_loaded?(reader) and
         function_exported?(reader, :thread_participation, 3) do
      case reader.thread_participation(scope, user_id, pairs) do
        {:ok, wrote} -> {:ok, wrote}
        {:error, _reason} -> {:error, :source_unavailable}
      end
    else
      {:error, :source_unavailable}
    end
  end

  defp latest_states(scope, keys) do
    reader = ClickHouseReader.impl()

    if is_atom(reader) and not is_nil(reader) and SystemsRuntime.Proc.ensure_loaded?(reader) and
         function_exported?(reader, :latest_states, 2) do
      case reader.latest_states(scope, keys) do
        {:ok, rows} -> {:ok, rows}
        {:error, _reason} -> {:error, :source_unavailable}
      end
    else
      {:error, :source_unavailable}
    end
  end

  # Slack ts "1792700000.000100" is the mirror's microsecond key.
  defp ts_keys(ts) do
    keys =
      Enum.map(ts, fn
        value when is_binary(value) ->
          case Regex.run(~r/^(\d{1,12})\.(\d{6})$/, value) do
            [_, seconds, micros] ->
              String.to_integer(seconds) * 1_000_000 + String.to_integer(micros)

            nil ->
              nil
          end

        _other ->
          nil
      end)

    if Enum.all?(keys, &is_integer/1),
      do: {:ok, Enum.uniq(keys)},
      else: {:error, :invalid_request}
  end

  defp scope(connect),
    do: %{"tenant_id" => connect["tenant_id"], "workspace_id" => connect["workspace_id"]}

  defp lookup(token, connect, email) do
    user =
      token
      |> SlackAPI.request_form("users.lookupByEmail", [email: email],
        timeout_ms: 1_000,
        pool_retries: 0
      )
      |> Map.get("user", %{})

    if is_binary(user["id"]) and Regex.match?(~r/^[UW][A-Z0-9]+$/, user["id"]) and
         user["team_id"] == connect["workspace_id"] and
         normalize_email(get_in(user, ["profile", "email"]) || "") == email and
         not Enum.any?(
           ~w(deleted is_bot is_app_user is_restricted is_ultra_restricted),
           &(user[&1] == true)
         ) do
      profile = user["profile"] || %{}

      names =
        [profile["display_name"], profile["real_name"], user["real_name"], user["name"]]
        |> Enum.map(&present/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      if names != [], do: seed_user_name(connect, user["id"], hd(names))

      {:ok,
       %{
         slack_user_id: user["id"],
         workspace_id: connect["workspace_id"],
         timezone: present(user["tz"]) || "Etc/UTC",
         names: names,
         title: present(profile["title"])
       }}
    else
      :error
    end
  rescue
    _error in SlackAPI.Error -> :error
  end

  defp channel_view(channel), do: %{id: channel["id"], name: channel["name"]}

  # The mirror serves Slack-shaped messages, with the channel added.
  defp message_view(message) do
    bot? = present(message["bot_id"]) != nil or message["subtype"] == "bot_message"

    %{
      channel_id: message["channel"],
      ts: message["ts"],
      thread_ts: present(message["thread_ts"]),
      actor_kind: if(bot?, do: "bot", else: "user"),
      actor_id: present(message["user"]) || present(message["bot_id"]),
      subtype: present(message["subtype"]),
      text: message["text"] || "",
      reactions: reactions(message["reactions"])
    }
  end

  # Who reacted with what: a reaction is often the whole answer.
  defp reactions(list) when is_list(list) do
    for %{"name" => name} = reaction <- list,
        is_binary(name),
        users = Enum.filter(List.wrap(reaction["users"]), &is_binary/1),
        users != [],
        do: %{name: name, users: Enum.take(users, 10)}
  end

  defp reactions(_none), do: []

  # A mirror row, in the same shape as `message_view/1`.
  defp row_view(row) do
    %{
      channel_id: row["channel_id"],
      ts: row["message_ts"],
      thread_ts: present(row["thread_ts"]),
      actor_kind:
        if(row["actor_kind"] in ["bot", "app"] or row["subtype"] == "bot_message",
          do: "bot",
          else: "user"
        ),
      actor_id: present(row["actor_id"]),
      subtype: present(row["subtype"]),
      text: row["text"] || ""
    }
  end

  defp cursor_opts(%{ts_us: ts_us, channel_id: channel_id})
       when is_integer(ts_us) and is_binary(channel_id),
       do: [cursor_ts_us: ts_us, cursor_channel_id: channel_id]

  defp cursor_opts(_cursor), do: []

  defp cursor_view({ts_us, channel_id}), do: %{ts_us: ts_us, channel_id: channel_id}
  defp cursor_view(_cursor), do: nil

  defp date(us),
    do: us |> DateTime.from_unix!(:microsecond) |> DateTime.to_date() |> Date.to_iso8601()

  defp normalize_email(email), do: email |> to_string() |> String.trim() |> String.downcase()

  defp provider_error(%SlackAPI.Error{retry_after: seconds})
       when is_integer(seconds) and seconds > 0,
       do: {:error, {:rate_limited, seconds}}

  defp provider_error(_error), do: {:error, :source_unavailable}

  defp present(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp present(_value), do: nil

  defp blank?(value), do: is_nil(present(value))

  defp channel_cache_key(connect, channel_id) do
    {:channel, connect["tenant_id"], connect["connect_id"], connect["connect_generation"],
     channel_id}
  end

  defp user_name_cache_key(connect, user_id) do
    {:user_name, connect["tenant_id"], connect["workspace_id"], user_id}
  end

  defp seed_message_user_name(connect, message) when is_map(message) do
    if is_nil(present(message["bot_id"])) and message["subtype"] != "bot_message" do
      label =
        present(message["actor_label"]) ||
          present(get_in(message, ["user_profile", "display_name"])) ||
          present(get_in(message, ["user_profile", "real_name"])) ||
          present(message["username"])

      seed_user_name(connect, message["user"], label)
    end
  end

  defp seed_message_user_name(_connect, _message), do: :ok

  defp seed_row_user_name(connect, row) when is_map(row) do
    if row["actor_kind"] not in ["bot", "app"] and row["subtype"] != "bot_message" do
      seed_user_name(connect, row["actor_id"], row["actor_label"])
    end
  end

  defp seed_row_user_name(_connect, _row), do: :ok

  defp seed_user_name(connect, user_id, raw_name) do
    if is_binary(user_id) and Regex.match?(~r/^[UW][A-Z0-9]{2,32}$/, user_id) do
      if name = present(raw_name) do
        cache_put(user_name_cache_key(connect, user_id), name, @user_name_ttl_ms)
      end
    end

    :ok
  end

  defp cache_table do
    case SystemsRuntime.ETS.whereis(@cache_table) do
      :undefined ->
        try do
          SystemsRuntime.ETS.new(@cache_table, [
            :named_table,
            :public,
            :set,
            read_concurrency: true,
            write_concurrency: true
          ])
        rescue
          ArgumentError -> @cache_table
        end

      _ ->
        @cache_table
    end
  end

  defp cache_get(key) do
    now = SystemsClock.monotonic_time(:millisecond)

    case SystemsRuntime.ETS.lookup(cache_table(), key) do
      [{^key, value, expires_at}] when expires_at > now -> {:ok, value}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp cache_put(key, value, ttl_ms) do
    tab = cache_table()
    now = SystemsClock.monotonic_time(:millisecond)
    _ = SystemsRuntime.ETS.select_delete(tab, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])

    if SystemsRuntime.ETS.info(tab, :size) >= @cache_max_entries do
      _ = SystemsRuntime.ETS.delete_all_objects(tab)
    end

    SystemsRuntime.ETS.insert(tab, {key, value, now + ttl_ms})
    :ok
  rescue
    ArgumentError -> :ok
  end
end
