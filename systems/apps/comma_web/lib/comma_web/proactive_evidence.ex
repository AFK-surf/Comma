defmodule CommaWeb.ProactiveEvidence do
  @moduledoc """
  The current state of a matter's links, read once before the matter reaches
  the Router: whether a GitHub Actions run is still failing, whether a pull
  request or issue is still open, who spoke last in the Slack thread, and,
  for a message posted straight in a channel, what the channel said in the
  hour after it. The Router decides with it, for example to stay quiet about
  a failure that a rerun already fixed or a mention the owner already
  answered in the channel.

  Only selected matters (proactive check candidates, tracked open threads, and
  selected Routine decision items) are read, at most three links each, with the
  owner's own managed GitHub or Slack grant. A link that cannot be read is left out.
  """

  alias CommaWeb.{
    ProactiveMatters,
    RecommendationMemberIdentity,
    RecommendationOAuthSource,
    SlackLocalMirror
  }

  alias SalixAgent.Tools.Web

  @limit 3
  @web_limit 2
  @thread_tail 3
  @channel_after_tail 5
  @thread_participants_limit 6
  @text_bytes 200
  @web_title_chars 160
  @web_text_chars 1_200
  # People answer a channel message in the channel as often as in its thread;
  # the hour after it holds the answer.
  @channel_window 3600
  @channel_narrow_window 600
  @channel_tight_window 120
  @channel_mid_window 1800
  @channel_before_limit 5
  @channel_limit 100

  @excluded_web_hosts ~w(
    slack.com github.com api.github.com raw.githubusercontent.com
    mail.google.com outlook.office.com outlook.live.com
    calendar.google.com drive.google.com docs.google.com
    linear.app notion.so www.notion.so feishu.cn larksuite.com
  )
  @tracking_host_prefixes ~w(track. click. links. pixel. email. cdn. static. assets. images. img. auth. login. sso. billing. pay. checkout.)
  @sensitive_path_re ~r/(?:^|[\/._-])(unsubscribe|opt[-_]?out|manage[-_]?preferences|email[-_]?preferences|tracking|pixel|beacon|open\.php|click\.php|auth|oauth\d*|login|sign[-_]?in|sso|verify|confirm|activate|reset|password|magic|token|invite|invitation|billing|invoice|receipt|checkout|payment|redirect|redir|goto)(?:$|[\/._-])/i
  @token_segment_re ~r/\/(?:[a-f0-9]{24,}|(?=[A-Za-z0-9_-]*[A-Z])(?=[A-Za-z0-9_-]*[0-9])[A-Za-z0-9_-]{24,})(?:\/|$)/
  @asset_ext_re ~r/\.(png|jpe?g|gif|webp|svg|ico|css|js|woff2?|ttf|eot|pdf|zip|tar|gz|mp4|mov|mp3|wav)$/i
  @safe_official_query_keys MapSet.new(~w(
    id col page p art article articleid cid nid docid infoid newsid type cat tab lang view no
  ))
  @safe_official_query_val_re ~r/^[A-Za-z0-9._-]{1,64}$/

  @doc "Public HTTPS content URLs found in `text`, normalized and filtered by `sanitize_public_fetch_url/1`."
  def external_urls(text) when is_binary(text) do
    text
    |> Comma.ProactiveText.scan_https_urls()
    |> Enum.flat_map(fn url ->
      case sanitize_public_fetch_url(url) do
        {:ok, clean} -> [clean]
        :error -> []
      end
    end)
    |> Enum.uniq()
  end

  def external_urls(_text), do: []

  @doc """
  Shared policy boundary for every automatic third-party Exa URL fetch
  (both link unfurling and `ProactiveResearch` `web_read`).

  Normalizes trailing-dot hostnames, strips `#fragment`s, rejects userinfo,
  query strings (unless `allow_safe_query: true` is passed for a verified
  official institutional host with short read-only locator parameters),
  malformed or double percent-encoding, provider/tracking hosts,
  static assets, high-entropy token path segments, and sensitive auth/billing/
  capability paths (on both raw and percent-decoded paths), then verifies
  `SalixAgent.Tools.Web.public_url?/1` on the exact URL sent to Exa.
  """
  def sanitize_public_fetch_url(url, opts \\ [])

  def sanitize_public_fetch_url(url, opts) when is_binary(url) and is_list(opts) do
    url = String.trim(url)
    allow_safe_query? = Keyword.get(opts, :allow_safe_query, false)

    with true <- byte_size(url) in 1..512,
         %URI{
           scheme: "https",
           userinfo: userinfo,
           host: host,
           port: port,
           path: path,
           query: query
         } =
           uri <- URI.parse(url),
         true <-
           userinfo in [nil, ""] and port in [nil, 443] and is_binary(host) and is_binary(path),
         host_down = host |> String.downcase() |> String.trim_trailing("."),
         true <- host_down != "",
         true <- valid_fetch_query?(query, url, allow_safe_query?),
         true <- path not in ["", "/"] or (allow_safe_query? and is_binary(query) and query != ""),
         false <- excluded_host?(host_down),
         false <- Enum.any?(@tracking_host_prefixes, &String.starts_with?(host_down, &1)),
         {:ok, decoded_path} <- decode_safe_path(path),
         false <- Regex.match?(@asset_ext_re, path) or Regex.match?(@asset_ext_re, decoded_path),
         false <-
           Regex.match?(@sensitive_path_re, path) or
             Regex.match?(@sensitive_path_re, decoded_path),
         false <-
           Regex.match?(@token_segment_re, path) or Regex.match?(@token_segment_re, decoded_path),
         clean = URI.to_string(%URI{uri | host: host_down, fragment: nil}),
         true <- byte_size(clean) <= 512 and Web.public_url?(clean) do
      {:ok, clean}
    else
      _ -> :error
    end
  end

  def sanitize_public_fetch_url(_url, _opts), do: :error

  defp valid_fetch_query?(query, _url, _allow_safe_query?) when query in [nil, ""], do: true

  defp valid_fetch_query?(query, url, true) when is_binary(query) do
    byte_size(query) <= 120 and
      not Regex.match?(~r/%(?![0-9a-fA-F]{2})|%25/i, query) and
      CommaWeb.ProactiveWatch.official_source_url?(url) and
      safe_official_query_params?(query)
  end

  defp valid_fetch_query?(_query, _url, _allow_safe_query?), do: false

  defp safe_official_query_params?(query) do
    pairs = String.split(query, "&", trim: false)

    pairs != [] and length(pairs) <= 4 and
      Enum.all?(pairs, fn pair ->
        case String.split(pair, "=", parts: 2) do
          [k, v] ->
            k_down = String.downcase(k)

            MapSet.member?(@safe_official_query_keys, k_down) and
              Regex.match?(@safe_official_query_val_re, v)

          _ ->
            false
        end
      end)
  end

  defp decode_safe_path(path) when is_binary(path) do
    cond do
      # Fail closed on malformed percent-escapes or double-encoded sequences (`%25`).
      Regex.match?(~r/%(?![0-9a-fA-F]{2})/, path) ->
        :error

      Regex.match?(~r/%25/i, path) ->
        :error

      true ->
        decoded = URI.decode(path)

        if String.valid?(decoded) and not Regex.match?(~r/[\x00-\x1F\x7F\\]/, decoded) and
             not Enum.any?(String.split(decoded, "/"), &(&1 in [".", ".."])) do
          {:ok, decoded}
        else
          :error
        end
    end
  end

  defp excluded_host?(host) do
    Enum.any?(@excluded_web_hosts, fn blocked ->
      host == blocked or String.ends_with?(host, "." <> blocked)
    end)
  end

  @doc "The links of a matter to read, newest item first, at most #{@limit}."
  def targets(matter, opts \\ []) do
    items =
      [matter]
      |> ProactiveMatters.items()
      |> Enum.sort_by(&(get_in(&1, ["facts", "ts"]) || ""), :desc)

    opts =
      if Enum.any?(items, &junk_item?/1),
        do: Keyword.put(opts, :web, false),
        else: opts

    items
    |> Enum.flat_map(&targets_of(&1, opts))
    |> Enum.uniq()
    |> Enum.take(@limit)
  end

  defp junk_item?(item), do: CommaWeb.ProactiveTrust.untrusted?(item)

  defp targets_of(item, opts) do
    if junk_item?(item) do
      []
    else
      targets_of_trusted(item, opts)
    end
  end

  defp targets_of_trusted(item, opts) do
    include_web? = Keyword.get(opts, :web, true)
    text = Enum.map_join([item["url"], item["excerpt"]], "\n", &(&1 || ""))

    runs =
      for [_, repo, id] <- Regex.scan(~r<github\.com/([\w.-]+/[\w.-]+)/actions/runs/(\d+)>, text),
          do: {:github, "https://api.github.com/repos/#{repo}/actions/runs/#{id}", :run}

    pulls =
      for [_, repo, kind, number] <-
            Regex.scan(~r<github\.com/([\w.-]+/[\w.-]+)/(pull|issues)/(\d+)>, text),
          do:
            {:github, "https://api.github.com/repos/#{repo}/#{endpoint(kind)}/#{number}", :issue}

    owner = item["recipient"]
    facts = if is_map(item["facts"]), do: item["facts"], else: %{}

    channel_name =
      case facts["channelName"] do
        name when is_binary(name) and name != "" -> name
        _ -> nil
      end

    user_names = if is_map(facts["userNames"]), do: facts["userNames"], else: %{}
    channel_names = if is_map(facts["channelNames"]), do: facts["channelNames"], else: %{}

    threads =
      case Comma.ProviderDisplay.parse_slack_permalink(item["url"]) do
        {:ok, %{reply?: true, channel: channel, thread_ts: thread, message_ts: since}} ->
          url =
            CommaWeb.SlackWebAPI.url("conversations.replies", %{
              "channel" => channel,
              "ts" => thread,
              "limit" => 50
            })

          ctx = %{
            source_url: item["url"],
            channel_id: channel,
            channel_name: channel_name,
            user_names: user_names,
            channel_names: channel_names
          }

          [{:slack, url, {:thread, owner, since, ctx}}]

        {:ok, %{reply?: false, channel: channel, message_ts: ts, message_seconds: seconds}}
        when is_binary(ts) and is_integer(seconds) ->
          url =
            CommaWeb.SlackWebAPI.url("conversations.history", %{
              "channel" => channel,
              "oldest" => ts,
              "latest" => Integer.to_string(seconds + @channel_window),
              "limit" => @channel_limit
            })

          ctx = %{
            source_url: item["url"],
            channel_id: channel,
            channel_name: channel_name,
            ts: ts,
            seconds: seconds,
            need_before: missing_search_previous?(item),
            user_names: user_names,
            channel_names: channel_names
          }

          [{:slack, url, {:channel_after, owner, ctx}}]

        _ ->
          []
      end

    web =
      if include_web? and unfurl_allowed_item?(item) do
        body =
          Enum.map_join([item["excerpt"], get_in(item, ["context", "text"])], "\n", &(&1 || ""))

        body
        |> external_urls()
        |> Enum.reject(&(&1 == item["url"]))
        |> Enum.take(@web_limit)
        |> Enum.map(&{:web, &1, :web_page})
      else
        []
      end

    threads ++ runs ++ pulls ++ web
  end

  @doc """
  Whether `item` may trigger automatic third-party Exa URL fetching (link
  unfurling or `ProactiveResearch` `web_read`). Private Gmail/Outlook mail and
  junk mail are never permitted; only Slack messages and watched-term
  `mentions_your_work` items qualify.
  """
  def unfurl_allowed_item?(item) when is_map(item) do
    rel = item["relationship"]
    toolkit = item["toolkit"]
    url = item["url"] || ""

    cond do
      CommaWeb.ProactiveTrust.untrusted?(item) -> false
      rel == "mentions_your_work" -> true
      toolkit == "slack" -> true
      toolkit in ~w(gmail outlook) -> false
      rel == "posted_where_your_work_is" -> true
      String.contains?(url, ".slack.com/archives/") -> true
      true -> false
    end
  end

  def unfurl_allowed_item?(_item), do: false

  @doc """
  Whether `ProactiveResearch` may run `web_read` for `matter`. In addition to
  the primary item being permitted, any grouped untrusted item or private
  Gmail/Outlook item (outside watched-term `mentions_your_work`) blocks
  `web_read` for the whole matter so related private mail cannot inherit a
  Slack member's fetch permission.
  """
  def unfurl_allowed_matter?(matter) when is_map(matter) do
    unfurl_allowed_item?(matter) and
      not Enum.any?(ProactiveMatters.items([matter]), &blocks_matter_web_read?/1)
  end

  def unfurl_allowed_matter?(_matter), do: false

  defp blocks_matter_web_read?(item) when is_map(item) do
    CommaWeb.ProactiveTrust.untrusted?(item) or
      (item["toolkit"] in ~w(gmail outlook) and item["relationship"] != "mentions_your_work")
  end

  defp blocks_matter_web_read?(_item), do: false

  defp endpoint("pull"), do: "pulls"
  defp endpoint("issues"), do: "issues"

  defp missing_search_previous?(%{
         "context" => %{"kind" => "search_neighbors", "text" => text}
       })
       when is_binary(text) do
    not String.contains?(text, "previous:") and not String.contains?(text, "previous_2:")
  end

  defp missing_search_previous?(_item), do: false

  @doc """
  Reads `targets` with `get`, a function from provider and URL to
  `{:ok, body}`. Returns one summary per link that could be read.
  """
  def read(targets, get) do
    for {provider, url, kind} <- targets,
        summary = read_target(provider, url, kind, get),
        summary != nil,
        do: summary
  end

  defp read_target(:slack, url, {:channel_after, owner, %{} = ctx} = kind, get) do
    case get.(:slack, url) do
      {:ok, %{"ok" => true, "messages" => messages} = body} when is_list(messages) ->
        with {immediate_msgs, all_msgs, truncated?} <- resolve_channel_after(ctx, body, get),
             {:ok, thread_replies, thread_truncated?} <- fetch_root_thread_replies(ctx, get) do
          before_msgs = fetch_channel_before(ctx, get)

          summarize_channel_after(
            owner,
            ctx,
            immediate_msgs,
            all_msgs,
            truncated?,
            before_msgs,
            thread_replies,
            thread_truncated?
          )
        else
          :incomplete -> nil
        end

      {:ok, body} ->
        summarize(kind, body)

      _ ->
        nil
    end
  end

  defp read_target(provider, url, kind, get) do
    case get.(provider, url) do
      {:ok, body} -> summarize(kind, body)
      _ -> nil
    end
  end

  # Slack `conversations.history` returns the newest `limit` messages closest to
  # `latest`, so when a channel has more than `@channel_limit` messages in the
  # hour (`has_more: true`), the replies immediately after `ts` are truncated.
  # Narrow `latest` closer to `ts` to recover the immediate replies without
  # losing owner replies already seen in the later slice.
  defp resolve_channel_after(
         %{channel_id: channel, ts: ts, seconds: seconds} = ctx,
         %{"messages" => messages, "has_more" => true},
         get
       )
       when is_binary(channel) and is_binary(ts) and is_integer(seconds) do
    tail = Enum.reverse(messages)
    strict? = Map.get(ctx, :strict_channel_after) == true

    case fetch_channel_window(channel, ts, seconds + @channel_narrow_window, get) do
      {:ok, narrow_msgs, true} ->
        narrow_chron = Enum.reverse(narrow_msgs)

        case fetch_channel_window(channel, ts, seconds + @channel_tight_window, get) do
          {:ok, [_ | _] = tight_msgs, tight_more?} ->
            immediate = Enum.reverse(tight_msgs)
            all = merge_chronological([immediate, narrow_chron, tail])

            truncated? =
              tight_more? or gap_after?(seconds + @channel_tight_window, narrow_msgs) or
                gap_after?(seconds + @channel_narrow_window, messages)

            {immediate, all, truncated?}

          {:ok, [], _} ->
            {narrow_chron, merge_chronological([narrow_chron, tail]), true}

          _ ->
            if strict?,
              do: :incomplete,
              else: {narrow_chron, merge_chronological([narrow_chron, tail]), true}
        end

      {:ok, [_ | _] = narrow_msgs, false} ->
        immediate = Enum.reverse(narrow_msgs)
        all = merge_chronological([immediate, tail])
        {immediate, all, gap_after?(seconds + @channel_narrow_window, messages)}

      {:ok, [], false} ->
        case fetch_channel_window(channel, ts, seconds + @channel_mid_window, get) do
          {:ok, [_ | _] = mid_msgs, mid_more?} ->
            immediate = Enum.reverse(mid_msgs)
            all = merge_chronological([immediate, tail])
            {immediate, all, mid_more? or gap_after?(seconds + @channel_mid_window, messages)}

          {:ok, [], _} ->
            {tail, tail, true}

          _ ->
            if strict?, do: :incomplete, else: {tail, tail, true}
        end

      _ ->
        if strict?, do: :incomplete, else: {tail, tail, true}
    end
  end

  defp resolve_channel_after(_ctx, %{"messages" => messages} = body, _get) do
    chron = Enum.reverse(messages)
    {chron, chron, body["has_more"] == true}
  end

  defp fetch_channel_window(channel, oldest_ts, latest_seconds, get) do
    url =
      CommaWeb.SlackWebAPI.url("conversations.history", %{
        "channel" => channel,
        "oldest" => oldest_ts,
        "latest" => Integer.to_string(latest_seconds),
        "limit" => @channel_limit
      })

    case get.(:slack, url) do
      {:ok, %{"ok" => true, "messages" => messages} = body} when is_list(messages) ->
        {:ok, messages, body["has_more"] == true}

      _ ->
        :error
    end
  end

  defp fetch_channel_before(%{need_before: true, channel_id: channel, ts: ts}, get)
       when is_binary(channel) and is_binary(ts) do
    url =
      CommaWeb.SlackWebAPI.url("conversations.history", %{
        "channel" => channel,
        "latest" => ts,
        "inclusive" => "false",
        "limit" => @channel_before_limit
      })

    case get.(:slack, url) do
      {:ok, %{"ok" => true, "messages" => messages}} when is_list(messages) ->
        target_ts = ts_value(ts)

        messages
        |> Enum.filter(&(ts_value(&1["ts"]) > 0.0 and ts_value(&1["ts"]) < target_ts))
        |> Enum.sort_by(&ts_value(&1["ts"]))
        |> Enum.take(-@channel_before_limit)

      _ ->
        []
    end
  end

  defp fetch_channel_before(_ctx, _get), do: []

  defp fetch_root_thread_replies(%{channel_id: channel, ts: ts} = ctx, get)
       when is_binary(channel) and is_binary(ts) do
    url =
      CommaWeb.SlackWebAPI.url("conversations.replies", %{
        "channel" => channel,
        "ts" => ts,
        "limit" => 50
      })

    case get.(:slack, url) do
      {:ok, %{"ok" => true, "messages" => [_root | rest]} = body} ->
        replies = Enum.filter(rest, &later?(&1["ts"], ts))
        {:ok, replies, body["has_more"] == true}

      {:ok, %{"ok" => true, "messages" => messages}} when is_list(messages) ->
        {:ok, [], false}

      _ ->
        if Map.get(ctx, :strict_channel_after) == true, do: :incomplete, else: {:ok, [], false}
    end
  end

  defp fetch_root_thread_replies(_ctx, _get), do: {:ok, [], false}

  defp gap_after?(window_end_seconds, tail_messages) when is_list(tail_messages) do
    valid_ts =
      tail_messages
      |> Enum.map(&ts_value(&1["ts"]))
      |> Enum.filter(&(&1 > 0.0))

    case valid_ts do
      [] -> true
      values -> Enum.min(values) > window_end_seconds
    end
  end

  defp merge_chronological(lists) do
    lists
    |> List.flatten()
    |> Enum.uniq_by(&(&1["ts"] || &1))
    |> Enum.sort_by(&ts_value(&1["ts"]))
  end

  @doc """
  Reads the matter's links with the owner's managed grants and bounded Exa web
  contents. Options:
  - `:web` (default `true`): whether to unfurl public HTTPS web links via Exa.
  - `:deadline` (monotonic ms): optional deadline for member reads and web page fallback.
  - `:expected_subjects` (`%{source_id => subject}`): when provided, restricts
    managed reads to sources present in the map and verifies that each live
    resolved identity still matches its recorded subject before any mirror or
    provider read.
  - `:allow_mirror` (default `true`): forwarded to
    `RecommendationOAuthSource.member_get/6` to bypass the tenant-wide Slack
    mirror when `false`.
  - `:retry` (default `true`): forwarded to
    `RecommendationOAuthSource.member_get/6`.
  - `:strict_channel_after` (default `false`): when `true`, skips a Slack
    `channel_after` target whose narrowing sub-window fetch errors instead of
    returning a partial tail fallback.
  """
  def linked(workspace, owner, sources, matter, opts \\ []) do
    include_web? = Keyword.get(opts, :web, true)
    deadline = Keyword.get(opts, :deadline)
    expected_subjects = Keyword.fetch(opts, :expected_subjects)
    allow_mirror = Keyword.fetch(opts, :allow_mirror)
    retry = Keyword.fetch(opts, :retry)
    strict_channel_after? = Keyword.get(opts, :strict_channel_after, false) == true

    grants =
      for %{"enabled" => true, "kind" => "managed_oauth", "appId" => app} = source <-
            sources || [],
          app in ~w(github slack),
          subject_allowed?(expected_subjects, source["connectionId"]),
          into: %{},
          do: {app, source}

    if (not include_web? and map_size(grants) == 0) or deadline_expired?(deadline) do
      []
    else
      targets =
        matter
        |> targets(web: include_web?)
        |> Enum.filter(fn
          {:web, _, _} -> include_web?
          {provider, _, _} -> Map.has_key?(grants, Atom.to_string(provider))
        end)

      if targets == [] do
        []
      else
        get = fn
          :web, url ->
            case Web.contents([url],
                   max_characters: @web_text_chars,
                   deadline_ms: deadline,
                   receive_timeout: 8_000
                 ) do
              {:ok, [page | _]} -> {:ok, page}
              {:ok, []} -> {:error, :empty}
              {:error, reason} -> {:error, reason}
            end

          provider, url ->
            cond do
              deadline_expired?(deadline) ->
                {:error, :member_read_deadline}

              is_nil(grants[Atom.to_string(provider)]) ->
                {:error, :no_grant}

              true ->
                source = grants[Atom.to_string(provider)]

                member_opts =
                  case expected_subjects do
                    :error ->
                      []

                    {:ok, %{} = subjects} ->
                      [expected_subject: Map.get(subjects, source["connectionId"])]

                    {:ok, _invalid} ->
                      [expected_subject: nil]
                  end
                  |> maybe_put_bool_opt(:allow_mirror, allow_mirror)
                  |> maybe_put_bool_opt(:retry, retry)

                effective_deadline =
                  if is_integer(deadline),
                    do: deadline,
                    else: CommaWeb.RecommendationMemberRead.deadline()

                RecommendationOAuthSource.member_get(
                  workspace,
                  owner,
                  source,
                  url,
                  effective_deadline,
                  member_opts
                )
            end
        end

        slack_scope =
          with false <- deadline_expired?(deadline),
               true <- Enum.any?(targets, &(elem(&1, 0) == :slack)),
               %{} = slack_source <- grants["slack"],
               {:ok, %{"provider_workspace_id" => team_id} = identity} <-
                 RecommendationMemberIdentity.resolve(workspace, owner, slack_source),
               true <- subject_matches?(expected_subjects, slack_source["connectionId"], identity) do
            %{team_id: team_id, user_id: identity["provider_user_id"]}
          else
            _ -> %{}
          end
          |> then(fn scope ->
            if strict_channel_after?, do: Map.put(scope, :strict_channel_after, true), else: scope
          end)

        targets =
          if slack_scope == %{},
            do: targets,
            else: Enum.map(targets, &attach_slack_scope(&1, slack_scope))

        read(targets, get)
      end
    end
  end

  @doc """
  Returns entries from `fresh` whose live state is absent from or differs from
  `previous`. Entries missing from `fresh` (for example after a transient read
  failure) are not returned as changes.
  """
  def changed_entries(previous, fresh) when is_list(previous) and is_list(fresh) do
    previous_signatures =
      previous
      |> Enum.filter(&is_map/1)
      |> MapSet.new(&entry_signature/1)

    Enum.filter(fresh, fn entry ->
      is_map(entry) and not MapSet.member?(previous_signatures, entry_signature(entry))
    end)
  end

  def changed_entries(_previous, _fresh), do: []

  @doc """
  Returns whether `matter` has at least one GitHub or Slack link target backed
  by an enabled managed OAuth source.
  """
  def has_provider_targets?(sources, matter) do
    enabled =
      for %{"enabled" => true, "kind" => "managed_oauth", "appId" => app} <- sources || [],
          app in ~w(github slack),
          into: MapSet.new(),
          do: app

    MapSet.size(enabled) > 0 and
      matter
      |> targets(web: false)
      |> Enum.any?(fn {provider, _, _} -> MapSet.member?(enabled, Atom.to_string(provider)) end)
  end

  defp deadline_expired?(deadline) when is_integer(deadline),
    do: SystemsClock.monotonic_time(:millisecond) >= deadline

  defp deadline_expired?(_deadline), do: false

  defp maybe_put_bool_opt(opts, key, {:ok, value}) when is_boolean(value),
    do: Keyword.put(opts, key, value)

  defp maybe_put_bool_opt(opts, _key, _other), do: opts

  defp entry_signature(%{"kind" => kind} = entry)
       when kind in ~w(github_pull_request github_issue) do
    base =
      Map.take(
        entry,
        ~w(kind url state merged draft merged_at closed_at head_sha)
      )

    comments_count = entry["comments_count"] || entry["comments"]

    assignees =
      case entry["assignees"] do
        list when is_list(list) ->
          list |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()

        _ ->
          nil
      end

    base
    |> then(fn map ->
      if is_nil(comments_count), do: map, else: Map.put(map, "comments_count", comments_count)
    end)
    |> then(fn map ->
      if is_nil(assignees), do: map, else: Map.put(map, "assignees", assignees)
    end)
  end

  defp entry_signature(%{"kind" => "github_actions_run"} = entry) do
    Map.take(entry, ~w(kind url status conclusion attempt))
  end

  defp entry_signature(%{"kind" => "slack_thread"} = entry) do
    entry
    |> Map.take(~w(kind replies owner_replied owner_in_thread has_broadcast truncated))
    |> Map.put("latest", brief_signatures(entry["latest"]))
  end

  defp entry_signature(%{"kind" => "slack_channel_after"} = entry) do
    entry
    |> Map.take(~w(kind messages owner_replied truncated thread_replies thread_truncated))
    |> Map.put("first", brief_signatures(entry["first"]))
    |> Map.put("owner_reply", brief_signature(entry["owner_reply"]))
    |> Map.put("thread_latest", brief_signatures(entry["thread_latest"]))
  end

  defp entry_signature(entry), do: entry

  defp brief_signatures(list) when is_list(list), do: Enum.map(list, &brief_signature/1)
  defp brief_signatures(_other), do: []

  defp brief_signature(%{} = msg), do: Map.take(msg, ~w(ts text))
  defp brief_signature(_other), do: nil

  defp subject_allowed?(:error, _source_id), do: true

  defp subject_allowed?({:ok, %{} = subjects}, source_id),
    do: is_map(Map.get(subjects, source_id))

  defp subject_allowed?({:ok, _invalid}, _source_id), do: false

  defp subject_matches?(:error, _source_id, _identity), do: true

  defp subject_matches?({:ok, %{} = subjects}, source_id, identity),
    do: is_map(Map.get(subjects, source_id)) and identity == Map.get(subjects, source_id)

  defp subject_matches?({:ok, _invalid}, _source_id, _identity), do: false

  defp attach_slack_scope({:slack, url, {:thread, owner, since, %{} = ctx}}, scope),
    do: {:slack, url, {:thread, owner, since, Map.merge(ctx, scope)}}

  defp attach_slack_scope({:slack, url, {:channel_after, owner, %{} = ctx}}, scope),
    do: {:slack, url, {:channel_after, owner, Map.merge(ctx, scope)}}

  defp attach_slack_scope(target, _scope), do: target

  defp summarize(:run, %{"html_url" => url} = run),
    do: %{
      "url" => url,
      "kind" => "github_actions_run",
      "name" => run["name"],
      "status" => run["status"],
      "conclusion" => run["conclusion"],
      "attempt" => run["run_attempt"],
      "updated_at" => run["updated_at"]
    }

  defp summarize(:issue, %{"html_url" => url} = issue) do
    summary = %{
      "url" => url,
      "kind" =>
        if(Map.has_key?(issue, "merged"), do: "github_pull_request", else: "github_issue"),
      "title" => issue["title"],
      "state" => issue["state"],
      "merged" => issue["merged"]
    }

    summary =
      if Map.has_key?(issue, "draft"),
        do: Map.put(summary, "draft", issue["draft"] == true),
        else: summary

    summary
    |> maybe_put("author", issue_author(issue))
    |> maybe_put_list("assignees", issue_assignees(issue))
    |> maybe_put("head_sha", get_in(issue, ["head", "sha"]))
    |> maybe_put_int("comments", issue["comments"])
    |> maybe_put_int("comments_count", issue["comments"])
    |> maybe_put_int("review_comments", issue["review_comments"])
    |> maybe_put_int("changed_files", issue["changed_files"])
    |> maybe_put("merged_at", issue["merged_at"])
    |> maybe_put("closed_at", issue["closed_at"])
    |> maybe_put("updated_at", issue["updated_at"])
  end

  defp summarize(
         {:thread, owner, since, %{} = ctx},
         %{"ok" => true, "messages" => [root | _] = messages} = body
       ) do
    owner = owner || Map.get(ctx, :user_id)
    truncated? = body["has_more"] == true
    starter = message_sender_name(root, ctx)
    has_broadcast? = thread_has_broadcast?(messages)

    %{
      "kind" => "slack_thread",
      "replies" => length(messages) - 1,
      "owner_replied" => owner_spoke?(Enum.filter(tl(messages), &later?(&1["ts"], since)), owner),
      :owner_thread => if(owner_has_text_in?(messages, owner), do: ctx[:source_url]),
      "owner_in_thread" => owner_in_thread(messages, owner, truncated?),
      "human_participants" => thread_human_participants(messages, ctx),
      "latest" => messages |> Enum.take(-@thread_tail) |> Enum.map(&brief(&1, ctx))
    }
    |> maybe_put("starter", starter)
    |> maybe_put("root", if(length(messages) > @thread_tail, do: brief(root, ctx)))
    |> maybe_put("has_broadcast", if(has_broadcast?, do: true))
    |> maybe_put("truncated", if(truncated?, do: true))
    |> maybe_put_channel(resolve_channel_name(ctx))
  end

  # The channel's messages after a message posted straight in it, newest
  # first as Slack returns them, optionally paired with replies inside its thread.
  defp summarize(
         {:channel_after, owner, %{} = ctx},
         %{"ok" => true, "messages" => messages} = body
       )
       when is_list(messages) do
    after_it = Enum.reverse(messages)

    summarize_channel_after(
      owner,
      ctx,
      after_it,
      after_it,
      body["has_more"] == true,
      [],
      [],
      false
    )
  end

  defp summarize(:web_page, %{"url" => url} = page) when is_binary(url) do
    title = (page["title"] || "") |> String.trim() |> String.slice(0, @web_title_chars)
    text = (page["text"] || "") |> String.trim() |> String.slice(0, @web_text_chars)

    if title == "" and text == "" do
      nil
    else
      %{
        "kind" => "web_page",
        "url" => url,
        "title" => title,
        "text" => text
      }
      |> Map.reject(fn {_k, v} -> v == "" end)
    end
  end

  defp summarize(_kind, _body), do: nil

  defp issue_assignees(issue) when is_map(issue) do
    from_list =
      case issue["assignees"] do
        list when is_list(list) ->
          list
          |> Enum.map(fn
            %{"login" => login} when is_binary(login) -> String.trim(login)
            login when is_binary(login) -> String.trim(login)
            _ -> nil
          end)
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.uniq()

        _ ->
          []
      end

    if from_list != [] do
      from_list
    else
      case get_in(issue, ["assignee", "login"]) do
        login when is_binary(login) ->
          trimmed = String.trim(login)
          if trimmed != "", do: [trimmed], else: []

        _ ->
          []
      end
    end
  end

  defp maybe_put_list(map, key, list) when is_list(list) and list != [],
    do: Map.put(map, key, list)

  defp maybe_put_list(map, _key, _list), do: map

  defp summarize_channel_after(
         owner,
         ctx,
         immediate_msgs,
         all_msgs,
         truncated?,
         before_msgs,
         thread_replies,
         thread_truncated?
       ) do
    owner = owner || Map.get(ctx, :user_id)
    first_raw = Enum.take(immediate_msgs, @channel_after_tail)
    thread_tail = Enum.take(thread_replies, -@thread_tail)
    channel_owner_replied? = owner_spoke?(all_msgs, owner)
    thread_owner_replied? = if thread_replies != [], do: owner_spoke?(thread_replies, owner)

    owner_replied? =
      cond do
        channel_owner_replied? == true or thread_owner_replied? == true ->
          true

        thread_truncated? ->
          nil

        channel_owner_replied? == false or thread_owner_replied? == false ->
          false

        true ->
          nil
      end

    visible_msgs = first_raw ++ thread_tail

    owner_reply =
      if owner_replied? == true and not owner_has_text_in?(visible_msgs, owner) do
        case find_owner_reply(all_msgs ++ thread_replies, visible_msgs, owner) do
          nil -> nil
          msg -> brief(msg, ctx)
        end
      end

    before =
      case before_msgs do
        [_ | _] = msgs -> Enum.map(msgs, &brief(&1, ctx))
        _ -> nil
      end

    thread_latest =
      case thread_tail do
        [_ | _] = msgs -> Enum.map(msgs, &brief(&1, ctx))
        _ -> nil
      end

    %{
      "kind" => "slack_channel_after",
      "window_seconds" => @channel_window,
      "messages" => length(all_msgs),
      "owner_replied" => owner_replied?,
      :owner_thread => if(owner_has_text_in?(thread_replies, owner), do: ctx[:source_url]),
      "first" => Enum.map(first_raw, &brief(&1, ctx))
    }
    |> maybe_put("before", before)
    |> maybe_put("owner_reply", owner_reply)
    |> maybe_put("truncated", if(truncated?, do: true))
    |> maybe_put("thread_replies", if(thread_replies != [], do: length(thread_replies)))
    |> maybe_put("thread_latest", thread_latest)
    |> maybe_put("thread_truncated", if(thread_truncated?, do: true))
    |> maybe_put_channel(resolve_channel_name(ctx))
  end

  defp issue_author(%{"user" => %{"login" => login}}) when is_binary(login) and login != "",
    do: login

  defp issue_author(_issue), do: nil

  defp maybe_put(summary, _key, value) when value in [nil, ""], do: summary
  defp maybe_put(summary, key, value), do: Map.put(summary, key, value)

  defp maybe_put_int(summary, key, value) when is_integer(value) and value >= 0,
    do: Map.put(summary, key, value)

  defp maybe_put_int(summary, _key, _value), do: summary

  defp maybe_put_channel(summary, channel_name)
       when is_binary(channel_name) and channel_name != "",
       do: Map.put(summary, "channel", "#" <> channel_name)

  defp maybe_put_channel(summary, _channel_name), do: summary

  # After the item's message; without its ts, any reply counts.
  defp later?(_ts, nil), do: true
  defp later?(ts, since) when is_binary(ts), do: ts_value(ts) > ts_value(since)
  defp later?(_ts, _since), do: false

  defp ts_value(ts) do
    case Float.parse(ts) do
      {value, _} -> value
      :error -> 0.0
    end
  end

  defp owner_spoke?(_messages, nil), do: nil
  defp owner_spoke?(_messages, ""), do: nil
  defp owner_spoke?(messages, owner), do: Enum.any?(messages, &(&1["user"] == owner))

  defp owner_has_text_in?(messages, owner) when is_binary(owner) and owner != "" do
    Enum.any?(messages, fn msg ->
      msg["user"] == owner and is_nil(msg["bot_id"]) and is_binary(msg["text"]) and
        String.trim(msg["text"]) != ""
    end)
  end

  defp owner_has_text_in?(_messages, _owner), do: false

  @doc false
  def display(entries), do: Enum.map(List.wrap(entries), &Map.delete(&1, :owner_thread))

  defp find_owner_reply(messages, first_raw, owner) when is_binary(owner) and owner != "" do
    owner_msgs = Enum.filter(messages, &(&1["user"] == owner))

    text_reply =
      Enum.find(owner_msgs, fn msg ->
        is_binary(msg["text"]) and String.trim(msg["text"]) != ""
      end)

    cond do
      text_reply != nil -> text_reply
      owner_spoke?(first_raw, owner) -> nil
      true -> List.first(owner_msgs)
    end
  end

  defp find_owner_reply(_messages, _first_raw, _owner), do: nil

  defp owner_in_thread(_messages, owner, _truncated?)
       when not is_binary(owner) or owner == "",
       do: nil

  defp owner_in_thread([root | _] = messages, owner, truncated?) do
    cond do
      owner_spoke?(messages, owner) or owner in List.wrap(root["reply_users"]) or
          owner_mentioned?(messages, owner) ->
        true

      truncated? ->
        nil

      true ->
        false
    end
  end

  defp owner_mentioned?(messages, owner) when is_binary(owner) and owner != "" do
    Enum.any?(messages, fn msg ->
      msg["text"]
      |> Comma.ProviderDisplay.slack_user_mentions()
      |> Enum.any?(fn {id, _label} -> id == owner end)
    end)
  end

  defp thread_has_broadcast?(messages) do
    Enum.any?(messages, &Comma.ProviderDisplay.slack_broadcast?(&1["text"]))
  end

  defp bot_message?(%{} = message) do
    message["subtype"] == "bot_message" or
      (is_binary(message["bot_id"]) and message["bot_id"] != "") or
      is_map(message["bot_profile"])
  end

  defp bot_message?(_), do: false

  defp thread_human_participants(messages, ctx) do
    team_id = Map.get(ctx, :team_id)
    user_names = Map.get(ctx, :user_names, %{})

    messages
    |> Enum.reject(&bot_message?/1)
    |> Enum.map(& &1["user"])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.take(@thread_participants_limit)
    |> Enum.map(fn user_id -> resolve_user_name(user_id, team_id, user_names) || user_id end)
  end

  defp message_sender_name(message, ctx) do
    user_id = message["user"]
    team_id = Map.get(ctx, :team_id)
    user_names = Map.get(ctx, :user_names, %{})

    resolve_user_name(user_id, team_id, user_names) ||
      user_id || message["username"] || message["bot_id"]
  end

  defp resolve_channel_name(%{channel_name: name}) when is_binary(name) and name != "", do: name

  defp resolve_channel_name(%{team_id: team_id, user_id: user_id, channel_id: channel_id}) do
    case SlackLocalMirror.cached_channel_name(team_id, user_id, channel_id) do
      {:ok, name} -> name
      _ -> nil
    end
  end

  defp resolve_channel_name(_ctx), do: nil

  defp brief(message, ctx) do
    team_id = Map.get(ctx, :team_id)
    viewer_id = Map.get(ctx, :user_id)
    user_names = Map.get(ctx, :user_names, %{})
    channel_names = Map.get(ctx, :channel_names, %{})

    from = message_sender_name(message, ctx)

    raw_text = message["text"] || ""

    resolved_users =
      raw_text
      |> Comma.ProviderDisplay.slack_user_mentions()
      |> Enum.reduce(user_names, fn {id, _label}, acc ->
        case resolve_user_name(id, team_id, acc) do
          name when is_binary(name) -> Map.put(acc, id, name)
          _ -> acc
        end
      end)

    resolved_channels =
      ~r/<#([CG][A-Z0-9]+)(?:\|[^>]*)?>/
      |> Regex.scan(raw_text, capture: :all_but_first)
      |> List.flatten()
      |> Enum.reduce(channel_names, fn id, acc ->
        if Map.has_key?(acc, id) do
          acc
        else
          case SlackLocalMirror.cached_channel_name(team_id, viewer_id, id) do
            {:ok, name} -> Map.put(acc, id, name)
            _ -> acc
          end
        end
      end)

    text =
      raw_text
      |> Comma.ProviderDisplay.humanize_text(resolved_users, resolved_channels)
      |> String.trim()
      |> case do
        "" -> Comma.ProviderDisplay.slack_attachment_placeholder(message)
        non_empty -> String.slice(non_empty, 0, @text_bytes)
      end

    %{
      "from" => from,
      "ts" => message["ts"],
      "text" => text
    }
  end

  defp resolve_user_name(user_id, team_id, user_names)
       when is_binary(user_id) and user_id != "" do
    case user_names[user_id] do
      name when is_binary(name) and name != "" ->
        name

      _ ->
        case SlackLocalMirror.cached_user_name(team_id, user_id) do
          {:ok, name} -> name
          :miss -> nil
        end
    end
  end

  defp resolve_user_name(_user_id, _team_id, _user_names), do: nil
end
