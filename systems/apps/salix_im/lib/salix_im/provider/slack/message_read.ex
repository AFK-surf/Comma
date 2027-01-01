defmodule SalixIM.Provider.Slack.MessageRead do
  @moduledoc """
  Agent-facing Slack reads: history, replies, and search.

  History and replies share one request contract with Slack HTTP as a
  fallback. Search is `im_api.slack.search` against the local index only:
  there is no Slack `search.messages` path and no `search:read` scope.
  Mirror-only facts belong on the response: `stale` on a message that has a
  newer undrained observation, and `incomplete` when the request reached a
  range that is not indexed yet.

  `compact: true` turns a history or replies page into bounded metadata
  (`compact_parameter/0`). A background Loop's history, replies, or search
  read (detected by `loop_context?/0`) asks Slack whether the bot is still a
  member of a non-archived public or private channel (never a DM, group DM, or
  archived channel), and fails closed otherwise, so a stale mirror never serves
  private DMs or a channel the bot left. For `search`, an explicit `in:<channel>`
  is checked before reading the mirror; a cross-channel search checks OAuth
  credentials first, excludes DMs in the mirror query, filters remaining rows
  across bounded pages and bounded `conversations.info` checks with per-channel
  memoization, aborts unavailable on transient Slack errors, and stores Loop
  continuation cursors as opaque UUIDs in `SalixStore.SlackSearchWindows`.
  """

  require Logger

  import SalixIM.Provider.Util

  alias SalixIM.Provider.Slack.{API, Permalink, SearchQuery, ThreadHistory}
  alias SalixIM.SlackMessageMirror
  alias SalixIM.SlackMessageMirror.Row
  alias SalixIM.SlackMessageMirror.Reader
  alias SalixStore.{SlackMirrorBackfillLedger, SlackMirrorOutbox, SlackSearchWindows}

  @max_limit 1_000
  @default_limit 100
  @search_max 50
  @search_default 30
  # A search page must fit the model's view whole: hits past this many
  # serialized bytes move to the next page instead of spilling into a
  # `result_ref`, which parallel tool results share.
  @search_page_bytes 48 * 1024
  # Text up to this many characters stays whole; a longer one becomes a
  # window around the first matching term. Full text stays one
  # `get_thread_replies` / `get_channel_history` call away.
  @search_text_chars 400
  @search_snippet_chars 360
  @search_snippet_lead 120
  @search_params ~w(query count limit cursor sort sort_dir)
  @compact_page_size 30
  # Measured as the JSON string a Loop receives, so the page stays whole
  # inside the 16 KiB Loop tool reply (`SalixAgent.ScriptRun.bounded_envelope/4`).
  @max_compact_page_bytes 14_000
  @loop_channel_error "channel not available for loop read"
  @loop_search_max_pages 5
  @loop_max_channel_checks 15
  @loop_channel_info_timeout_ms 1_500
  @loop_transient_slack_errors ~w(ratelimited internal_error service_unavailable fatal_error request_timeout)

  @doc "The `compact` parameter of the Slack history and replies reads."
  def compact_parameter,
    do:
      "Optional boolean, default false. true returns each message as metadata only: ts, and when present thread_ts, user, bot_id, subtype, reply_count, edited_ts and stale, plus has_files, without text, blocks, files, tables, permalink or reactions, and a page of at most #{@compact_page_size} messages. A message is changed when its (ts, edited_ts) is new; read it without compact for its content. Mirror history and replies omit deleted messages and do not return deletion events. Paging (has_more, next_cursor) and incomplete stay as without compact."

  @spec history(term(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def history(_tenant, connect, params) when is_map(connect) and is_map(params) do
    with :ok <- require_fields(params, ["channel"]),
         {:ok, compact} <- compact_flag(params),
         {:ok, page_opts} <- page_opts(params, compact),
         :ok <- loop_channel_gate(connect, str(params["channel"])) do
      serve(:history, connect, str(params["channel"]), nil, params, page_opts)
    end
  end

  @spec replies(term(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def replies(_tenant, connect, params) when is_map(connect) and is_map(params) do
    before_ts = presence(str(params["before_ts"]))
    cursor = presence(str(params["cursor"]))

    with :ok <- require_fields(params, ["channel", "ts"]),
         :ok <- validate_thread_bounds(params, before_ts),
         {:ok, compact} <- compact_flag(params),
         {:ok, page_opts} <- page_opts(params, compact),
         :ok <- loop_channel_gate(connect, str(params["channel"])) do
      opts =
        page_opts
        |> Keyword.put(:cursor, cursor)
        |> Keyword.put(:latest, before_ts || page_opts[:latest])
        |> Keyword.put(:inclusive, if(before_ts, do: false, else: page_opts[:inclusive]))

      serve(:replies, connect, str(params["channel"]), str(params["ts"]), params, opts)
    end
  end

  @spec search(term(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def search(_tenant, connect, params) when is_map(connect) and is_map(params) do
    loop? = loop_context?()

    with :ok <- reject_unknown_search_params(params),
         {:ok, parsed} <- SearchQuery.parse(params["query"]),
         {:ok, count} <- search_count(params),
         {:ok, sort_dir} <- search_sort(params),
         {:ok, cursor} <- decode_search_cursor_param(connect, params, sort_dir, loop?) do
      after_us = date_us(parsed.after_date)

      case fetch_search_page(connect, parsed, count, sort_dir, cursor, loop?) do
        {:ok, page} ->
          annotate_search(connect, parsed, params["query"], page, after_us, sort_dir, loop?)

        {:error, :loop_channel_denied} ->
          {:error, @loop_channel_error}

        {:error, reason} ->
          {:error, search_error(reason)}
      end
    end
  end

  defp serve(kind, connect, channel, root_ts, params, opts) do
    limit = Keyword.fetch!(opts, :limit)
    compact = Keyword.fetch!(opts, :compact)

    with {:ok, envelope} <- fetch_page(kind, connect, channel, root_ts, opts),
         :ok <- check_compact_row_count(compact, envelope, limit) do
      exclude_ts =
        if kind == :replies and
             (params["root_already_preloaded"] == true or presence(str(params["cursor"]))),
           do: str(params["ts"])

      base_url = if(compact, do: nil, else: Permalink.resolve_for_read(connect))

      projected =
        ThreadHistory.result(envelope,
          before_ts: presence(str(params["before_ts"])),
          limit: limit,
          exclude_ts: exclude_ts,
          channel_id: channel,
          base_url: base_url,
          compact: compact
        )

      projected = annotate(kind, connect, channel, root_ts, projected, envelope, opts[:oldest])

      if compact, do: bound_compact(projected), else: {:ok, projected}
    end
  end

  # A compact page is refused whole, never cut: a cut page would lose rows
  # its cursor already skips. Checked on the fetched page, before projection
  # takes `limit` rows.
  defp check_compact_row_count(true, envelope, limit) do
    if length(List.wrap(envelope["messages"])) > limit,
      do: {:error, "compact page has more than #{limit} messages"},
      else: :ok
  end

  defp check_compact_row_count(false, _envelope, _limit), do: :ok

  defp bound_compact(page) do
    if byte_size(Jason.encode!(Jason.encode!(page))) > @max_compact_page_bytes,
      do: {:error, "compact page too large; retry with a smaller limit"},
      else: {:ok, page}
  end

  defp compact_flag(params) do
    case params["compact"] do
      flag when flag in [nil, false] -> {:ok, false}
      true -> {:ok, true}
      _other -> {:error, "compact must be a boolean"}
    end
  end

  @doc false
  @spec loop_channel_error() :: String.t()
  def loop_channel_error, do: @loop_channel_error

  @doc false
  @spec loop_context?(map() | nil) :: boolean()
  def loop_context?(context \\ SalixIM.Provider.current_tool_context()) do
    context = if is_map(context), do: context, else: %{}

    cond do
      str(context["loop_id"]) != "" ->
        true

      match?(%{"provider" => "loop"}, SalixStore.ActingPerson.origin(context)) ->
        true

      task_loop_context?(context) ->
        true

      match?(
        {:person, %{"provider" => provider}, _} when is_binary(provider) and provider != "loop",
        SalixStore.ActingPerson.get(context)
      ) ->
        false

      true ->
        Enum.any?(List.wrap(context["trusted_origins"]), &match?(%{"provider" => "loop"}, &1)) or
          Enum.any?(
            List.wrap(context["source_message_ids"]) ++
              List.wrap(context["activation_source_message_ids"]),
            &(is_binary(&1) and
                (String.starts_with?(&1, "loop:") or
                   String.starts_with?(&1, "task-loop-wake:loop:")))
          )
    end
  end

  defp task_loop_context?(context) when is_map(context) do
    gid = str(context["group_id"])
    cid = str(context["task_conversation_id"])

    if gid != "" and cid != "" do
      case SalixIM.TaskLoop.get(gid, cid) do
        {:ok, %{}} -> true
        {:ok, nil} -> false
        {:error, _} -> true
        _other -> true
      end
    else
      false
    end
  rescue
    _error -> true
  catch
    _kind, _value -> true
  end

  defp loop_channel_gate(connect, channel) do
    if loop_context?(), do: loop_channel_member(connect, channel), else: :ok
  end

  # Fails closed on any error or any missing or malformed fact: a Loop reads
  # only a channel the bot is still in, never a DM, a group DM or an archived
  # channel. Distinguishes deterministic denial from transient Slack HTTP or
  # transport errors so cross-channel search aborts unavailable instead of
  # caching a transient outage as denial.
  @doc false
  @spec loop_channel_member_status(map(), term()) :: :ok | :denied | {:error, :transient}
  def loop_channel_member_status(connect, channel) when is_map(connect) do
    channel = str(channel)

    cond do
      channel == "" or String.starts_with?(channel, ["D", "d"]) ->
        :denied

      true ->
        case slack_token(connect) do
          {:ok, token} ->
            case API.conversation_info(token, channel,
                   timeout_ms: @loop_channel_info_timeout_ms,
                   retry_rate_limited: false
                 ) do
              %{
                "id" => ^channel,
                "is_member" => true,
                "is_archived" => false,
                "is_im" => false,
                "is_mpim" => false
              } = info ->
                if info["is_channel"] == true or info["is_group"] == true,
                  do: :ok,
                  else: :denied

              _other ->
                :denied
            end

          {:error, _reason} ->
            :denied
        end
    end
  rescue
    error in [API.Error] ->
      if transient_loop_api_error?(error), do: {:error, :transient}, else: :denied

    _error ->
      {:error, :transient}
  catch
    _kind, _value ->
      {:error, :transient}
  end

  def loop_channel_member_status(_connect, _channel), do: :denied

  defp transient_loop_api_error?(%API.Error{status: status, body: body}) do
    status == 429 or
      (is_integer(status) and (status >= 500 or status == 408)) or
      is_nil(body) or
      (is_map(body) and body["error"] in @loop_transient_slack_errors)
  end

  # Fails closed on any error or any missing or malformed fact: a Loop reads
  # only a channel the bot is still in, never a DM, a group DM or an archived
  # channel. Checked once before each page is read (or memoized per channel
  # during cross-channel search).
  @doc false
  @spec loop_channel_member(map(), term()) :: :ok | {:error, String.t()}
  def loop_channel_member(connect, channel) do
    case loop_channel_member_status(connect, channel) do
      :ok -> :ok
      _other -> {:error, @loop_channel_error}
    end
  end

  defp fetch_page(kind, connect, channel, root_ts, opts) do
    case mirror_page(kind, connect, channel, root_ts, opts) do
      :disabled ->
        slack_page(kind, connect, channel, root_ts, opts)

      {:ok, page} ->
        {:ok, page_envelope(page)}

      {:error, reason} ->
        {:error, mirror_error(reason)}
    end
  end

  defp mirror_page(kind, connect, channel, root_ts, opts) do
    reader = Reader.impl()

    cond do
      not SlackMessageMirror.enabled?() ->
        :disabled

      not is_atom(reader) ->
        :disabled

      true ->
        _ = Code.ensure_loaded(reader)
        arity = if(kind == :history, do: 2, else: 3)

        if function_exported?(reader, kind, arity) do
          scope = scope(connect, channel)

          opts =
            opts
            |> Keyword.delete(:compact)
            |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)

          case kind do
            :history -> reader.history(scope, opts)
            :replies -> reader.replies(scope, root_ts, opts)
          end
        else
          :disabled
        end
    end
  end

  defp slack_page(kind, connect, channel, root_ts, opts) do
    body =
      %{
        "channel" => channel,
        "limit" => Keyword.fetch!(opts, :limit),
        "cursor" => opts[:cursor],
        "oldest" => opts[:oldest],
        "latest" => opts[:latest],
        "inclusive" => opts[:inclusive]
      }
      |> then(&if(kind == :replies, do: Map.put(&1, "ts", root_ts), else: &1))

    method = if(kind == :history, do: "conversations.history", else: "conversations.replies")
    slack_http(connect, method, body)
  end

  defp page_envelope(%{messages: messages, next_cursor: cursor, has_more?: has_more?}) do
    %{
      "messages" => messages,
      "has_more" => has_more?,
      "response_metadata" => %{"next_cursor" => cursor || ""},
      "source" => :mirror
    }
  end

  defp annotate(kind, connect, channel, root_ts, projected, %{"source" => :mirror}, oldest) do
    scope = scope(connect, channel)
    messages = List.wrap(projected["messages"])
    stale_set = MapSet.new(pending_ts(scope, Enum.map(messages, & &1["ts"])))

    messages =
      Enum.map(messages, fn message ->
        if MapSet.member?(stale_set, message["ts"]),
          do: Map.put(message, "stale", true),
          else: message
      end)

    projected
    |> Map.put("messages", messages)
    |> put_incomplete(kind, scope, root_ts, projected, oldest)
  end

  defp annotate(_kind, _connect, _channel, _root_ts, projected, _envelope, _oldest), do: projected

  defp put_incomplete(projected, kind, scope, root_ts, original, oldest) do
    case SlackMirrorBackfillLedger.watermark(scope) do
      {:ok, watermark} ->
        if older_unindexed?(kind, watermark, original, root_ts, oldest) do
          from = watermark["indexed_from_ts_us"]

          incomplete =
            if is_integer(from) and from > 0 do
              %{"reason" => "not_synced", "older_than" => slack_ts(from)}
            else
              %{"reason" => "not_synced"}
            end

          Map.put(projected, "incomplete", incomplete)
        else
          projected
        end

      {:error, _reason} ->
        if original["has_more"] == true do
          projected
        else
          Map.put(projected, "incomplete", %{"reason" => "not_synced"})
        end
    end
  end

  defp older_unindexed?(:replies, watermark, _projected, root_ts, _oldest) do
    with false <- watermark["exhausted"] == true,
         from when is_integer(from) and from > 0 <- watermark["indexed_from_ts_us"],
         {:ok, root_us} <- Row.slack_ts_micros(root_ts || "") do
      root_us < from
    else
      _other -> false
    end
  end

  defp older_unindexed?(:history, watermark, projected, _root_ts, oldest) do
    from = watermark["indexed_from_ts_us"]

    cond do
      watermark["exhausted"] == true -> false
      projected["has_more"] == true -> false
      not is_integer(from) or from <= 0 -> true
      true -> window_reaches_floor?(oldest, from)
    end
  end

  defp window_reaches_floor?(oldest, from_us) do
    case Row.slack_ts_micros(oldest || "") do
      {:ok, oldest_us} -> oldest_us < from_us
      _missing -> true
    end
  end

  defp pending_ts(scope, ts_list) do
    case SlackMirrorOutbox.pending_message_ts(scope, ts_list) do
      {:ok, pending} -> pending
      {:error, _reason} -> []
    end
  end

  defp page_opts(params, compact) do
    limit =
      case int_or(params["limit"], 0) do
        n when n <= 0 -> @default_limit
        n when n > @max_limit -> @max_limit
        n -> n
      end

    limit = if(compact, do: min(limit, @compact_page_size), else: limit)

    {:ok,
     [
       limit: limit,
       compact: compact,
       cursor: presence(str(params["cursor"])),
       oldest: presence(str(params["oldest"])),
       latest: presence(str(params["latest"])),
       inclusive: bool?(params["inclusive"])
     ]}
  end

  defp slack_http(connect, method, body) do
    with {:ok, token} <- slack_token(connect) do
      fields =
        body
        |> Enum.reject(fn {_key, value} -> value in [nil, "", []] end)
        |> Map.new(fn {key, value} -> {key, form_value(value)} end)

      {:ok, API.request_form(token, method, fields)}
    end
  rescue
    e in API.Error -> {:error, API.provider_error_message(e)}
  end

  defp slack_token(connect) do
    case Enum.map(~w(bot_token app_id workspace_id), &str(connect[&1])) do
      [token, _app_id, workspace_id] when token != "" and workspace_id != "" ->
        {:ok, API.installation(connect)}

      _missing ->
        {:error, "Slack connect is not OAuth-complete"}
    end
  end

  defp scope(connect, channel) do
    %{
      "tenant_id" => connect["tenant_id"],
      "workspace_id" => connect["workspace_id"],
      "channel_id" => channel
    }
  end

  defp validate_thread_bounds(params, nil) do
    if params["root_already_preloaded"] in [nil, true, false],
      do: :ok,
      else: {:error, "root_already_preloaded must be a boolean"}
  end

  defp validate_thread_bounds(params, before_ts) do
    conflicting =
      ["cursor", "oldest", "latest", "inclusive"]
      |> Enum.filter(fn key ->
        case params[key] do
          nil -> false
          value when is_binary(value) -> str(value) != ""
          _value -> true
        end
      end)

    cond do
      params["root_already_preloaded"] not in [nil, true, false] ->
        {:error, "root_already_preloaded must be a boolean"}

      not ThreadHistory.valid_timestamp?(before_ts) ->
        {:error, "before_ts must be a Slack message timestamp"}

      conflicting == [] ->
        :ok

      true ->
        {:error, "before_ts cannot be combined with #{Enum.join(conflicting, ", ")}"}
    end
  end

  defp require_fields(params, fields) do
    missing = Enum.filter(fields, &(str(params[&1]) == ""))

    if missing == [],
      do: :ok,
      else: {:error, Enum.join(missing, ", ") <> " required"}
  end

  defp mirror_error(:invalid_slack_mirror_read), do: "Slack history read is invalid"
  defp mirror_error(:invalid_slack_mirror_scope), do: "Slack history scope is invalid"
  defp mirror_error(reason), do: "Slack history is unavailable (#{inspect(reason)})"

  defp slack_ts(micros) when is_integer(micros) and micros >= 0 do
    seconds = div(micros, 1_000_000)
    fraction = micros |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
    "#{seconds}.#{fraction}"
  end

  defp bool?(value) when is_boolean(value), do: value

  defp bool?(value) when is_binary(value) do
    case String.downcase(String.trim(value)) do
      "true" -> true
      _other -> false
    end
  end

  defp bool?(_value), do: false

  defp form_value(value) when is_binary(value), do: value
  defp form_value(value) when is_boolean(value), do: to_string(value)
  defp form_value(value) when is_integer(value), do: Integer.to_string(value)
  defp form_value(value), do: to_string(value)

  defp reject_unknown_search_params(params) do
    extra =
      params
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 in @search_params))
      |> Enum.sort()

    if extra == [],
      do: :ok,
      else:
        {:error,
         "unknown parameter(s): #{Enum.join(extra, ", ")}; supported: query, count (or limit), cursor, sort, sort_dir"}
  end

  defp search_count(params) do
    has_count = Map.has_key?(params, "count")
    has_limit = Map.has_key?(params, "limit")

    case {has_count, has_limit} do
      {false, false} ->
        {:ok, @search_default}

      {true, false} ->
        parse_search_bound(params["count"], "count")

      {false, true} ->
        parse_search_bound(params["limit"], "limit")

      {true, true} ->
        with {:ok, count} <- parse_search_bound(params["count"], "count"),
             {:ok, limit} <- parse_search_bound(params["limit"], "limit") do
          if count == limit,
            do: {:ok, count},
            else: {:error, "pass either count or limit, not conflicting values"}
        end
    end
  end

  defp parse_search_bound(value, _field) when is_integer(value) and value in 1..@search_max,
    do: {:ok, value}

  defp parse_search_bound(_value, field),
    do: {:error, "#{field} must be an integer between 1 and #{@search_max}"}

  defp search_sort(params) do
    with :ok <- validate_sort(Map.fetch(params, "sort")),
         {:ok, dir} <- validate_sort_dir(Map.fetch(params, "sort_dir")) do
      {:ok, dir}
    end
  end

  defp validate_sort(:error), do: :ok
  defp validate_sort({:ok, "timestamp"}), do: :ok

  defp validate_sort({:ok, "score"}),
    do: {:error, "sort=score is not supported; sort is timestamp only"}

  defp validate_sort({:ok, other}),
    do: {:error, ~s(invalid sort #{format_invalid_value(other)}; only "timestamp" is supported)}

  defp validate_sort_dir(:error), do: {:ok, :desc}
  defp validate_sort_dir({:ok, "asc"}), do: {:ok, :asc}
  defp validate_sort_dir({:ok, "desc"}), do: {:ok, :desc}

  defp validate_sort_dir({:ok, other}),
    do: {:error, ~s(invalid sort_dir #{format_invalid_value(other)}; supported: "asc" or "desc")}

  defp format_invalid_value(nil), do: "null"
  defp format_invalid_value(value) when is_binary(value), do: ~s("#{value}")
  defp format_invalid_value(value), do: inspect(value)

  defp search_reader_opts(parsed, count, sort_dir, cursor, exclude_dm? \\ false) do
    [
      limit: count,
      patterns: search_patterns(parsed.clauses),
      exclude_patterns: Enum.map(parsed.exclude_terms, &like_pattern/1),
      actor_id: parsed.actor_id,
      channel_id: parsed.channel_id,
      exclude_dm: if(exclude_dm?, do: true, else: nil),
      after_us: date_us(parsed.after_date),
      after_date: date_iso(parsed.after_date),
      before_us: date_us(parsed.before_date),
      before_date: date_iso(parsed.before_date),
      has_file: parsed.has_file,
      sort_dir: sort_dir,
      cursor_ts_us: cursor[:ts_us],
      cursor_channel_id: cursor[:channel_id]
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" or value == [] end)
  end

  # One AND-group stays a flat list so existing readers keep a simple bind.
  # Several OR-groups nest: [[a, b], [c]] means (a AND b) OR c.
  defp search_patterns([terms]) when is_list(terms), do: Enum.map(terms, &like_pattern/1)

  defp search_patterns(clauses) when is_list(clauses),
    do: Enum.map(clauses, fn terms -> Enum.map(terms, &like_pattern/1) end)

  defp like_pattern(term) do
    escaped =
      term
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

    "%" <> escaped <> "%"
  end

  defp date_iso(nil), do: nil
  defp date_iso(%Date{} = date), do: Date.to_iso8601(date)

  defp date_us(nil), do: nil

  defp date_us(%Date{} = date) do
    days = Date.to_gregorian_days(date) - Date.to_gregorian_days(~D[1970-01-01])
    days * 86_400 * 1_000_000
  end

  defp decode_search_cursor_param(_connect, params, sort_dir, false) do
    case Map.fetch(params, "cursor") do
      :error -> {:ok, nil}
      {:ok, ""} -> {:ok, nil}
      {:ok, value} -> decode_search_cursor(value, sort_dir)
    end
  end

  defp decode_search_cursor_param(connect, params, sort_dir, true) do
    case Map.fetch(params, "cursor") do
      :error -> {:ok, nil}
      {:ok, ""} -> {:ok, nil}
      {:ok, value} -> decode_loop_search_cursor(connect, value, sort_dir)
    end
  end

  defp decode_loop_search_cursor(connect, token, sort_dir) when is_binary(token) do
    expected_connect_id = str(connect["connect_id"])
    expected_workspace_id = str(connect["workspace_id"])
    expected_sort_dir = Atom.to_string(sort_dir)

    with {:ok, scope} <- loop_window_scope(connect),
         {:ok, request, candidates, _expires_at} <- SlackSearchWindows.get(scope, token),
         true <- is_map(request),
         true <- request["kind"] == "slack.search.loop_cursor",
         true <- request["connect_id"] == expected_connect_id,
         true <- request["workspace_id"] == expected_workspace_id,
         true <- request["sort_dir"] == expected_sort_dir,
         [%{"ts_us" => ts_us, "channel_id" => channel_id}]
         when is_integer(ts_us) and ts_us >= 0 and is_binary(channel_id) and channel_id != "" <-
           candidates do
      {:ok, %{ts_us: ts_us, channel_id: channel_id}}
    else
      {:error, :search_metadata_unavailable} ->
        {:error, search_error(:loop_search_unavailable)}

      {:error, :loop_search_unavailable} ->
        {:error, search_error(:loop_search_unavailable)}

      _invalid ->
        {:error,
         "invalid cursor; pass next_cursor from the previous page unchanged (with the same sort_dir), or omit cursor on the first page"}
    end
  end

  defp decode_loop_search_cursor(_connect, _token, _sort_dir),
    do:
      {:error,
       "invalid cursor; pass next_cursor from the previous page unchanged (with the same sort_dir), or omit cursor on the first page"}

  defp encode_loop_search_cursor(connect, {ts_us, channel_id}, sort_dir)
       when is_integer(ts_us) and ts_us >= 0 and is_binary(channel_id) and channel_id != "" do
    with {:ok, scope} <- loop_window_scope(connect),
         {:ok, token} when is_binary(token) and token != "" <-
           SlackSearchWindows.put(
             scope,
             %{
               "kind" => "slack.search.loop_cursor",
               "connect_id" => str(connect["connect_id"]),
               "workspace_id" => str(connect["workspace_id"]),
               "sort_dir" => Atom.to_string(sort_dir)
             },
             [%{"ts_us" => ts_us, "channel_id" => channel_id}]
           ) do
      {:ok, token}
    else
      _error -> {:error, search_error(:loop_search_unavailable)}
    end
  end

  defp encode_loop_search_cursor(_connect, _cursor, _sort_dir),
    do: {:error, search_error(:loop_search_unavailable)}

  defp loop_window_scope(connect) when is_map(connect) do
    tenant_id = str(connect["tenant_id"])
    connect_id = str(connect["connect_id"])

    group_id =
      case str(SalixIM.Provider.current_tool_context()["group_id"]) do
        "" when connect_id != "" -> "connect:" <> connect_id
        "" -> ""
        gid -> gid
      end

    if tenant_id != "" and group_id != "" do
      {:ok, %{tenant_id: tenant_id, group_id: group_id}}
    else
      {:error, :loop_search_unavailable}
    end
  end

  defp loop_window_scope(_connect), do: {:error, :loop_search_unavailable}

  defp decode_search_cursor("*", _sort_dir),
    do:
      {:error,
       ~s(invalid cursor "*"; pass next_cursor from the previous page unchanged, or omit cursor on the first page)}

  defp decode_search_cursor(value, sort_dir) when is_binary(value) do
    dir = if(sort_dir == :asc, do: "a", else: "d")

    with {:ok, decoded} <- Base.url_decode64(value, padding: false),
         true <- not String.contains?(decoded, <<0>>),
         [decoded_dir, ts, channel] <- String.split(decoded, ":", parts: 3),
         true <- decoded_dir == dir,
         {ts_us, ""} <- Integer.parse(ts),
         true <- ts_us >= 0,
         true <- channel != "" do
      {:ok, %{ts_us: ts_us, channel_id: channel}}
    else
      _invalid ->
        {:error,
         "invalid cursor; pass next_cursor from the previous page unchanged (with the same sort_dir), or omit cursor on the first page"}
    end
  end

  defp decode_search_cursor(_value, _sort_dir),
    do:
      {:error,
       "invalid cursor; pass next_cursor from the previous page unchanged (with the same sort_dir), or omit cursor on the first page"}

  defp encode_search_cursor(nil, _sort_dir), do: ""

  defp encode_search_cursor({ts_us, channel_id}, sort_dir)
       when is_integer(ts_us) and is_binary(channel_id) do
    dir = if(sort_dir == :asc, do: "a", else: "d")
    Base.url_encode64("#{dir}:#{ts_us}:#{channel_id}", padding: false)
  end

  defp encode_search_cursor(_cursor, _sort_dir), do: ""

  defp fetch_search_page(connect, parsed, count, sort_dir, cursor, false) do
    mirror_search(connect, search_reader_opts(parsed, count, sort_dir, cursor))
  end

  defp fetch_search_page(connect, parsed, count, sort_dir, cursor, true) do
    cond do
      is_binary(parsed.channel_id) and parsed.channel_id != "" ->
        case loop_channel_member_status(connect, parsed.channel_id) do
          :ok ->
            mirror_search(connect, search_reader_opts(parsed, count, sort_dir, cursor))

          :denied ->
            {:error, :loop_channel_denied}

          {:error, :transient} ->
            {:error, :loop_search_unavailable}
        end

      true ->
        case slack_token(connect) do
          {:ok, _token} ->
            loop_cross_channel_search(
              connect,
              parsed,
              count,
              max(count, @search_default),
              sort_dir,
              cursor,
              cursor_tuple(cursor),
              @loop_search_max_pages,
              [],
              %{},
              0
            )

          {:error, _} ->
            {:error, :loop_channel_denied}
        end
    end
  end

  defp loop_cross_channel_search(
         connect,
         parsed,
         target_count,
         fetch_limit,
         sort_dir,
         cursor,
         entry_cursor,
         pages_left,
         kept_rev,
         cache,
         checks_used
       ) do
    opts = search_reader_opts(parsed, fetch_limit, sort_dir, cursor, true)

    with {:ok, page} <- mirror_search(connect, opts) do
      need = target_count - length(kept_rev)
      rows = List.wrap(page.messages)

      case filter_loop_search_rows(connect, rows, need, cache, checks_used) do
        {:error, :transient} ->
          {:error, :loop_search_unavailable}

        {:budget_exhausted, taken, _remaining, _cache, _checks_used, last_checked_row} ->
          kept = Enum.reverse(Enum.reverse(taken) ++ kept_rev)
          cut_cursor = message_cursor_tuple(last_checked_row) || entry_cursor

          {:ok,
           %{
             messages: kept,
             next_cursor: cut_cursor,
             has_more?: not is_nil(cut_cursor)
           }}

        {:ok, taken, remaining, cache, checks_used, _last_checked_row} ->
          kept_rev = Enum.reverse(taken) ++ kept_rev
          kept_count = length(kept_rev)

          cond do
            kept_count >= target_count ->
              kept = Enum.reverse(kept_rev)

              if remaining != [] do
                case message_cursor_tuple(List.last(kept)) do
                  {_ts_us, _ch} = cut_cursor ->
                    {:ok, %{messages: kept, next_cursor: cut_cursor, has_more?: true}}

                  nil ->
                    {:ok,
                     %{
                       messages: kept,
                       next_cursor: if(page.has_more? == true, do: page.next_cursor, else: nil),
                       has_more?: page.has_more? == true
                     }}
                end
              else
                has_more? = page.has_more? == true

                {:ok,
                 %{
                   messages: kept,
                   next_cursor: if(has_more?, do: page.next_cursor, else: nil),
                   has_more?: has_more?
                 }}
              end

            page.has_more? == true and not is_nil(cursor_map(page.next_cursor)) ->
              if pages_left > 1 and checks_used < @loop_max_channel_checks do
                loop_cross_channel_search(
                  connect,
                  parsed,
                  target_count,
                  fetch_limit,
                  sort_dir,
                  cursor_map(page.next_cursor),
                  page.next_cursor,
                  pages_left - 1,
                  kept_rev,
                  cache,
                  checks_used
                )
              else
                {:ok,
                 %{
                   messages: Enum.reverse(kept_rev),
                   next_cursor: page.next_cursor,
                   has_more?: true
                 }}
              end

            true ->
              {:ok, %{messages: Enum.reverse(kept_rev), next_cursor: nil, has_more?: false}}
          end
      end
    end
  end

  defp filter_loop_search_rows(connect, rows, need, cache, checks_used) do
    filter_loop_search_rows(connect, rows, need, [], cache, checks_used, nil)
  end

  defp filter_loop_search_rows(_connect, [], _need, taken_rev, cache, checks_used, last_checked),
    do: {:ok, Enum.reverse(taken_rev), [], cache, checks_used, last_checked}

  defp filter_loop_search_rows(
         _connect,
         remaining,
         0,
         taken_rev,
         cache,
         checks_used,
         last_checked
       ),
       do: {:ok, Enum.reverse(taken_rev), remaining, cache, checks_used, last_checked}

  defp filter_loop_search_rows(
         connect,
         [row | rest] = remaining,
         need,
         taken_rev,
         cache,
         checks_used,
         last_checked
       ) do
    channel = str(row["channel"])

    cond do
      channel == "" or String.starts_with?(channel, ["D", "d"]) ->
        filter_loop_search_rows(connect, rest, need, taken_rev, cache, checks_used, row)

      true ->
        case Map.fetch(cache, channel) do
          {:ok, true} ->
            filter_loop_search_rows(
              connect,
              rest,
              need - 1,
              [row | taken_rev],
              cache,
              checks_used,
              row
            )

          {:ok, false} ->
            filter_loop_search_rows(connect, rest, need, taken_rev, cache, checks_used, row)

          :error when checks_used >= @loop_max_channel_checks ->
            {:budget_exhausted, Enum.reverse(taken_rev), remaining, cache, checks_used,
             last_checked}

          :error ->
            case loop_channel_member_status(connect, channel) do
              :ok ->
                filter_loop_search_rows(
                  connect,
                  rest,
                  need - 1,
                  [row | taken_rev],
                  Map.put(cache, channel, true),
                  checks_used + 1,
                  row
                )

              :denied ->
                filter_loop_search_rows(
                  connect,
                  rest,
                  need,
                  taken_rev,
                  Map.put(cache, channel, false),
                  checks_used + 1,
                  row
                )

              {:error, :transient} ->
                {:error, :transient}
            end
        end
    end
  end

  defp cursor_tuple(%{ts_us: ts_us, channel_id: channel_id})
       when is_integer(ts_us) and ts_us >= 0 and is_binary(channel_id) and channel_id != "" do
    {ts_us, channel_id}
  end

  defp cursor_tuple(_other), do: nil

  defp cursor_map({ts_us, channel_id})
       when is_integer(ts_us) and ts_us >= 0 and is_binary(channel_id) and channel_id != "" do
    %{ts_us: ts_us, channel_id: channel_id}
  end

  defp cursor_map(_other), do: nil

  defp message_cursor_tuple(message) when is_map(message) do
    with {:ok, ts_us} <- Row.slack_ts_micros(message["ts"] || ""),
         channel when is_binary(channel) and channel != "" <- message["channel"] do
      {ts_us, channel}
    else
      _invalid -> nil
    end
  end

  defp message_cursor_tuple(_other), do: nil

  defp mirror_search(connect, opts) do
    reader = Reader.impl()

    cond do
      not SlackMessageMirror.enabled?() ->
        {:error, :search_unavailable}

      not is_atom(reader) ->
        {:error, :search_unavailable}

      true ->
        _ = Code.ensure_loaded(reader)

        if function_exported?(reader, :search, 2) do
          reader.search(workspace_scope(connect), opts)
        else
          {:error, :search_unavailable}
        end
    end
  end

  defp annotate_search(connect, parsed, query, page, after_us, sort_dir, loop?) do
    base_url = Permalink.resolve_for_read(connect)
    patterns = term_patterns(parsed.clauses)

    summaries =
      Enum.map(List.wrap(page.messages), fn message ->
        channel = message["channel"] || parsed.channel_id

        summary =
          message
          |> ThreadHistory.summary(keep_channel: true, channel_id: channel, base_url: base_url)
          |> search_snippet(patterns)

        {message, summary}
      end)

    envelope =
      %{
        "query" => to_string(query || ""),
        "messages" => [],
        "has_more" => page.has_more? == true,
        "response_metadata" => %{
          "next_cursor" =>
            if(loop?, do: "", else: encode_search_cursor(page.next_cursor, sort_dir))
        }
      }
      |> put_search_incomplete(connect, parsed, after_us)

    {kept, has_more?, next_cursor_tuple, envelope} =
      fit_search_page(summaries, envelope, parsed, sort_dir, page.next_cursor)

    with {:ok, next_cursor} <-
           finalize_search_cursor(connect, has_more?, next_cursor_tuple, sort_dir, loop?) do
      messages = Enum.map(kept, &elem(&1, 0))
      stale_set = search_stale_set(connect, parsed.channel_id, messages)

      summaries =
        Enum.map(kept, fn {message, summary} ->
          if MapSet.member?(stale_set, {message["channel"] || parsed.channel_id, message["ts"]}),
            do: Map.put(summary, "stale", true),
            else: summary
        end)

      {:ok,
       envelope
       |> Map.put("has_more", has_more?)
       |> Map.put("response_metadata", %{"next_cursor" => next_cursor})
       |> Map.put("messages", summaries)}
    end
  end

  # Keeps the longest prefix of hits whose serialized page fits
  # @search_page_bytes, and always the first hit so a page makes progress.
  # Each hit is charged for a possible `"stale":true` too, so the stale
  # annotation added after the cut cannot push the page over. A cut page
  # continues from its own last hit, never from the reader's cursor, which
  # points past the hits dropped here.
  defp fit_search_page(summaries, envelope, parsed, sort_dir, page_next_cursor) do
    # Room for the longest cursor a cut page can carry: a microsecond
    # timestamp past the year 2286 and a 32-character channel id (also larger
    # than a 36-byte opaque UUID cursor).
    cursor_room =
      byte_size(
        encode_search_cursor({9_999_999_999_999_999, String.duplicate("C", 32)}, sort_dir)
      )

    base = byte_size(Jason.encode!(envelope)) + cursor_room
    stale_bytes = byte_size(~s(,"stale":true))

    {kept, _bytes} =
      Enum.reduce_while(summaries, {[], base}, fn {_message, summary} = hit, {kept, bytes} ->
        bytes = bytes + byte_size(Jason.encode!(summary)) + stale_bytes + 1

        if kept == [] or bytes <= @search_page_bytes,
          do: {:cont, {[hit | kept], bytes}},
          else: {:halt, {kept, bytes}}
      end)

    kept = Enum.reverse(kept)

    with true <- length(kept) < length(summaries),
         {message, _summary} = List.last(kept),
         {:ok, ts_us} <- Row.slack_ts_micros(message["ts"] || ""),
         channel when is_binary(channel) and channel != "" <-
           message["channel"] || parsed.channel_id do
      {kept, true, {ts_us, channel}, envelope}
    else
      # Without a cursor key for the cut point the whole page goes out, so no
      # hit is skipped.
      _uncut ->
        has_more? = envelope["has_more"] == true
        next_cursor = if(has_more?, do: page_next_cursor, else: nil)

        {if(length(kept) < length(summaries), do: summaries, else: kept), has_more?, next_cursor,
         envelope}
    end
  end

  defp finalize_search_cursor(_connect, false, _next_cursor, _sort_dir, _loop?), do: {:ok, ""}
  defp finalize_search_cursor(_connect, true, nil, _sort_dir, _loop?), do: {:ok, ""}

  defp finalize_search_cursor(_connect, true, next_cursor, sort_dir, false),
    do: {:ok, encode_search_cursor(next_cursor, sort_dir)}

  defp finalize_search_cursor(connect, true, next_cursor, sort_dir, true),
    do: encode_loop_search_cursor(connect, next_cursor, sort_dir)

  defp search_snippet(%{"text" => text} = summary, patterns) when is_binary(text) do
    length = String.length(text)

    if length <= @search_text_chars do
      summary
    else
      start =
        case first_hit(text, patterns) do
          nil -> 0
          hit -> hit |> Kernel.-(@search_snippet_lead) |> max(0)
        end

      start = start |> min(length - @search_snippet_chars) |> max(0)
      window = String.slice(text, start, @search_snippet_chars)
      prefix = if(start > 0, do: "...", else: "")
      suffix = if(start + @search_snippet_chars < length, do: "...", else: "")

      summary
      |> Map.put("text", prefix <> window <> suffix)
      |> Map.put("truncated", true)
    end
  end

  defp search_snippet(summary, _patterns), do: summary

  # Query terms in query order, compiled once per search.
  defp term_patterns(clauses) do
    clauses
    |> Enum.concat()
    |> Enum.flat_map(fn term ->
      with true <- is_binary(term) and term != "",
           {:ok, regex} <- Regex.compile(Regex.escape(term), "iu") do
        [regex]
      else
        _invalid -> []
      end
    end)
  end

  # Character offset of the first query term, in query order, found in text.
  defp first_hit(text, patterns) do
    Enum.find_value(patterns, fn regex ->
      case Regex.run(regex, text, return: :index) do
        [{byte, _len} | _] -> text |> binary_part(0, byte) |> String.length()
        nil -> nil
      end
    end)
  end

  defp search_stale_set(connect, channel_id, messages) when is_binary(channel_id) do
    ts_list = Enum.map(messages, & &1["ts"])

    case SlackMirrorOutbox.pending_message_ts(scope(connect, channel_id), ts_list) do
      {:ok, pending} -> MapSet.new(Enum.map(pending, &{channel_id, &1}))
      {:error, _reason} -> MapSet.new()
    end
  end

  defp search_stale_set(connect, _channel_id, messages) do
    pairs =
      messages
      |> Enum.map(&{&1["channel"], &1["ts"]})
      |> Enum.reject(fn {channel, ts} -> channel in [nil, ""] or ts in [nil, ""] end)

    case SlackMirrorOutbox.pending_message_keys(workspace_scope(connect), pairs) do
      {:ok, pending} -> MapSet.new(pending)
      {:error, _reason} -> MapSet.new()
    end
  end

  defp put_search_incomplete(projected, connect, parsed, after_us) do
    after_us = after_us || 0

    case SlackMirrorBackfillLedger.coverage(
           workspace_scope(connect),
           parsed.channel_id,
           after_us
         ) do
      {:ok, :complete} ->
        projected

      {:ok, {:incomplete, older}} when is_integer(older) and older > 0 ->
        Map.put(projected, "incomplete", %{
          "reason" => "not_synced",
          "older_than" => slack_ts(older)
        })

      {:ok, :not_synced} ->
        Map.put(projected, "incomplete", %{"reason" => "not_synced"})

      {:ok, {:incomplete, _}} ->
        Map.put(projected, "incomplete", %{"reason" => "not_synced"})

      {:error, _reason} ->
        Map.put(projected, "incomplete", %{"reason" => "not_synced"})
    end
  end

  defp workspace_scope(connect) do
    %{
      "tenant_id" => connect["tenant_id"],
      "workspace_id" => connect["workspace_id"]
    }
  end

  defp search_error(:search_unavailable),
    do: "Slack search is unavailable (message index is not configured)"

  defp search_error(:loop_search_unavailable),
    do: "Slack search is temporarily unavailable; retry later"

  defp search_error(:invalid_slack_mirror_read), do: "Slack search is invalid"
  defp search_error(:invalid_slack_mirror_scope), do: "Slack search scope is invalid"

  defp search_error({:read_over_budget, detail}) do
    {code, reason} = classify_over_budget_detail(detail)

    Logger.warning(
      "slack.search read over budget reason=#{reason}" <>
        if(is_integer(code), do: " code=#{code}", else: "")
    )

    "Slack search is unavailable; narrow with in:, from:, after:, or a longer keyword"
  end

  defp search_error(reason), do: "Slack search is unavailable (#{inspect(reason)})"

  defp classify_over_budget_detail(%{code: code}) when is_integer(code),
    do: {code, over_budget_reason(code)}

  defp classify_over_budget_detail(%{"code" => code}) when is_integer(code),
    do: {code, over_budget_reason(code)}

  defp classify_over_budget_detail(atom)
       when atom in [
              :too_many_rows,
              :timeout_exceeded,
              :max_execution_time,
              :too_slow,
              :memory_limit_exceeded,
              :too_many_bytes,
              :over_budget
            ],
       do: {nil, Atom.to_string(atom)}

  defp classify_over_budget_detail(_other), do: {nil, "over_budget"}

  defp over_budget_reason(158), do: "too_many_rows"
  defp over_budget_reason(159), do: "timeout_exceeded"
  defp over_budget_reason(160), do: "too_slow"
  defp over_budget_reason(241), do: "memory_limit_exceeded"
  defp over_budget_reason(307), do: "too_many_bytes"
  defp over_budget_reason(_code), do: "over_budget"
end
