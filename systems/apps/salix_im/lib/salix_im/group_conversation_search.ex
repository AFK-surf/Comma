defmodule SalixIM.GroupConversationSearch do
  @moduledoc """
  Cross-Group conversation search and read within one Salix Tenant.

  Authorization comes exclusively from the caller Group's control record
  (`search_group_ids`, validated and bounded by `Salix.Control.Groups`).
  Every target Group must belong to the caller's Tenant and remain visible.

  Privacy boundaries enforced at the source before any hit or message reaches
  the calling Agent:
    * private chats (`user_chat`, Slack `D*` and `G*`, Feishu/Lark `p2p`, QQ
      `c2c`/`private`, voice and iMessage) are excluded. A Feishu/Lark chat is
      read only when the mirror holds proof that it is a group chat
      (`search_group_chats` of the mirror reader, then `group_chat_row?/1`):
      a row the bot sent
      or a history page carries no chat type, so a single row cannot show that
      its chat is not private;
    * a Task is excluded when it, or any Task or Conversation it was created
      from, came from such a chat;
    * Agent execution transcripts (`SessionHistory`) are never searched or read.

  Groups that share a Slack workspace or a Feishu/Lark/QQ app share one mirror
  index: one search sends each distinct mirror query once and returns a shared
  message once, for the lowest authorized `group_id` that admits it. Feishu and
  Lark chat and message ids are the same for every app of one provider tenant,
  so when Groups connect different Feishu/Lark bot apps that are all in one
  group chat, a message of that chat is also returned once, for the lowest
  authorized `group_id` that admits it.
  """

  alias SalixIM.{Conversations, FeishuMessageMirror, GroupDirectory, LarkMessageRecord}
  alias SalixIM.{ProviderConnects, QQMessageRecord, SlackMessageMirror}
  alias SalixIM.Provider.Slack.SearchQuery
  alias SalixIM.SlackMessageMirror.Reader
  alias SalixStore.{ConversationSearch, Ids}

  @hit_prefix "ghit1."
  @default_limit 20
  @max_limit 50
  @default_read_limit 30
  @max_read_limit 50
  @max_query_bytes 500
  @search_deadline_ms 8_000
  @mirror_concurrency 8
  @max_mirror_rows 100
  @max_lineage_depth 8
  # A Feishu/Lark/QQ read anchored on a hit also takes the replies of the
  # minute after it.
  @read_after_hit_us 60_000_000
  @private_chat_types ["p2p", "c2c", "direct", "private"]
  @private_origin_chat_types ["im", "mpim", "p2p", "c2c", "direct", "private"]
  @private_providers ["voice", "imessage"]

  @doc """
  Authorized target Groups for `caller_group_id`, ordered by `group_id`.
  """
  @spec authorized_groups(String.t()) ::
          {:ok,
           %{
             tenant_id: String.t(),
             groups: [%{group_id: String.t(), name: String.t()}]
           }}
          | {:error, term()}
  def authorized_groups(caller_group_id) when is_binary(caller_group_id) do
    with {:ok, caller} <- GroupDirectory.get_group(String.trim(caller_group_id)) do
      tenant_id = text(caller["tenant_id"])

      groups =
        caller["search_group_ids"]
        |> List.wrap()
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == "" or &1 == caller["group_id"]))
        |> Enum.uniq()
        |> Enum.filter(&Ids.valid_group_id_for_tenant?(&1, tenant_id))
        |> Enum.flat_map(fn target_id ->
          case GroupDirectory.get_group(target_id, tenant_id) do
            {:ok, target} ->
              [%{group_id: target_id, name: group_name(target)}]

            _unavailable ->
              []
          end
        end)
        |> Enum.sort_by(& &1.group_id)

      {:ok, %{tenant_id: tenant_id, groups: groups}}
    end
  end

  def authorized_groups(_caller_group_id), do: {:error, :invalid_group_id}

  @doc "Search authorized target Groups' Task conversations and public/room IM mirrors."
  @spec search(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def search(caller_group_id, args) when is_binary(caller_group_id) and is_map(args) do
    with {:ok, query} <- validate_query(args),
         {:ok, limit} <- validate_limit(args, @default_limit, @max_limit),
         {:ok, %{tenant_id: tenant_id, groups: authorized}} <- authorized_groups(caller_group_id),
         :ok <- ensure_configured(authorized),
         {:ok, selected} <- select_groups(authorized, args),
         {:ok, hits} <- run_search(tenant_id, selected, query, limit) do
      {:ok,
       %{
         "query" => query,
         "groups" => Enum.map(selected, &%{"group_id" => &1.group_id, "group_name" => &1.name}),
         "hits" => hits
       }}
    end
  end

  def search(_caller_group_id, _args), do: {:error, :invalid_arguments}

  @doc "Read bounded context for one `hit_id` returned by `search/2`, re-checking authorization."
  @spec read(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def read(caller_group_id, args) when is_binary(caller_group_id) and is_map(args) do
    with {:ok, locator} <- decode_hit_id(value(args, "hit_id")),
         {:ok, limit} <- validate_limit(args, @default_read_limit, @max_read_limit),
         {:ok, %{tenant_id: tenant_id, groups: authorized}} <- authorized_groups(caller_group_id),
         :ok <- ensure_configured(authorized),
         {:ok, target} <- find_authorized_group(authorized, locator["g"]) do
      read_located(tenant_id, target, locator, limit)
    end
  end

  def read(_caller_group_id, _args), do: {:error, :invalid_arguments}

  @doc "CXO global read Task search (`SalixIM.CxoTaskSearch.search/2`)."
  defdelegate cxo_search(caller_group_id, args), to: SalixIM.CxoTaskSearch, as: :search

  @doc "CXO global read Task read (`SalixIM.CxoTaskSearch.read/2`)."
  defdelegate cxo_read(caller_group_id, args), to: SalixIM.CxoTaskSearch, as: :read

  @doc "CXO global read Task listing by time window (`SalixIM.CxoTaskSearch.list_window/2`)."
  defdelegate cxo_list(caller_group_id, args), to: SalixIM.CxoTaskSearch, as: :list_window

  @doc "CXO global read IM mirror search (`SalixIM.CxoImMirrorSearch.search/2`)."
  defdelegate cxo_search_im(caller_group_id, args), to: SalixIM.CxoImMirrorSearch, as: :search

  @doc "CXO global read IM mirror context read (`SalixIM.CxoImMirrorSearch.read/2`)."
  defdelegate cxo_read_im(caller_group_id, args), to: SalixIM.CxoImMirrorSearch, as: :read

  # ---------------------------------------------------------------------------
  # Search execution
  # ---------------------------------------------------------------------------

  # Task conversations and IM mirrors are searched at once under one deadline.
  # A source that misses it is left out; the search fails only when both do.
  defp run_search(tenant_id, selected, query, limit) do
    deadline = SystemsClock.monotonic_time(:millisecond) + @search_deadline_ms

    tasks =
      SystemsRuntime.Task.async(fn ->
        search_task_conversations(selected, query, limit)
      end)

    mirrors =
      SystemsRuntime.Task.async(fn ->
        search_im_mirrors(tenant_id, selected, query, limit, deadline)
      end)

    case {await_by(tasks, deadline), await_by(mirrors, deadline)} do
      {:timeout, :timeout} ->
        {:error, :search_timeout}

      {task_hits, im_hits} ->
        hits =
          (List.wrap(found(task_hits)) ++ List.wrap(found(im_hits)))
          |> Enum.sort_by(&hit_sort_key/1, :desc)
          |> Enum.take(limit)
          |> Enum.map(&Map.drop(&1, ["__sort_us__", "__message__"]))

        {:ok, hits}
    end
  end

  defp await_by(task, deadline) do
    case SystemsClock.yield(task, remaining_ms(deadline)) ||
           SystemsRuntime.Task.shutdown(task, :brutal_kill) do
      {:ok, hits} -> {:ok, hits}
      _missed -> :timeout
    end
  end

  defp found({:ok, hits}), do: hits
  defp found(:timeout), do: []

  defp remaining_ms(deadline), do: max(deadline - SystemsClock.monotonic_time(:millisecond), 1)

  defp search_task_conversations(selected, query, limit) do
    group_ids = Enum.map(selected, & &1.group_id)
    by_id = Map.new(selected, &{&1.group_id, &1})

    raw_hits =
      if ConversationSearch.configured?() and ConversationSearch.ready?() do
        case ConversationSearch.search_groups(group_ids, query, limit: limit) do
          {:ok, rows} -> rows
          {:error, _} -> []
        end
      else
        Enum.flat_map(group_ids, fn group_id ->
          case Conversations.search_group_conversations_by_keywords(group_id, query, limit: limit) do
            {:ok, rows} -> Enum.map(rows, &Map.put(&1, "group_id", group_id))
            {:error, _} -> []
          end
        end)
      end

    Enum.flat_map(raw_hits, fn hit ->
      group_id = text(hit["group_id"])
      conv_id = text(hit["conversation_id"])

      with %{} = target <- Map.get(by_id, group_id),
           {:ok, record} <- admissible_task_conversation(target, conv_id) do
        updated_us = conversation_timestamp_us(record, hit)

        locator =
          %{"k" => "conversation", "g" => group_id, "c" => conv_id}
          |> put_positive("seq", hit["message_seq"])

        [
          %{
            "hit_id" => encode_hit_id(locator),
            "group_id" => group_id,
            "group_name" => target.name,
            "source" => "task_conversation",
            "conversation_id" => conv_id,
            "title" => non_empty(record["title"], text(hit["title"])),
            "snippet" => task_hit_snippet(hit),
            "timestamp" => iso8601_from_us(updated_us),
            "__sort_us__" => updated_us
          }
        ]
      else
        _excluded -> []
      end
    end)
  end

  # A Task is admissible when neither it nor anything it was created from is
  # private. Its lineage (`parent_conversation_id`,
  # `origin_task_conversation_id`) is read in the same Group, at most
  # `@max_lineage_depth` levels up; a parent that is not a Task, cannot be
  # read, or lies deeper excludes it.
  @doc """
  `{:ok, record}` when the Task `conversation_id` of `group_id` passes the
  cross-Group origin rules: neither it nor anything it was created from came
  from a private chat, and it is no privacy chat's Task and no cross-Swarm
  ask's Task. `:excluded`
  otherwise.
  """
  @spec admissible_task(String.t(), String.t()) :: {:ok, map()} | :excluded
  def admissible_task(group_id, conversation_id),
    do: admissible_task_conversation(%{group_id: group_id}, conversation_id)

  defp admissible_task_conversation(target, conv_id) do
    with {:ok, record} <- Conversations.get_group_conversation_record(target.group_id, conv_id),
         true <- task_record?(record),
         false <- Conversations.privacy_task?(record),
         false <- Conversations.cross_swarm_ask_task?(record),
         false <- Conversations.group_triage_task?(record),
         :ok <- admissible_lineage(target, record) do
      {:ok, record}
    else
      _ -> :excluded
    end
  end

  defp task_record?(record),
    do: (record["kind"] || record["conversation_kind"]) == "agent_task"

  defp admissible_lineage(target, record) do
    own_id = text(record["conversation_id"])

    case task_origin(record) do
      {:ok, next} ->
        walk_lineage(
          target,
          Enum.map(next, &{&1, 1}),
          MapSet.new([own_id])
        )

      :restricted ->
        :restricted
    end
  end

  defp walk_lineage(_target, [], _visited), do: :ok

  defp walk_lineage(target, [{conv_id, depth} | rest], visited) do
    cond do
      MapSet.member?(visited, conv_id) ->
        walk_lineage(target, rest, visited)

      depth > @max_lineage_depth ->
        :restricted

      true ->
        with {:ok, record} <-
               Conversations.get_group_conversation_record(target.group_id, conv_id),
             true <- task_record?(record),
             {:ok, next} <- task_origin(record) do
          walk_lineage(
            target,
            rest ++ Enum.map(next, &{&1, depth + 1}),
            MapSet.put(visited, conv_id)
          )
        else
          _private_or_unreadable -> :restricted
        end
    end
  end

  # `{:ok, conversations it was created from}`, or `:restricted` when the
  # record's own origin is private.
  defp task_origin(record) do
    refs =
      case record["source_refs"] do
        %{} = refs -> refs
        _none -> %{}
      end

    if restricted_task_origin?(refs) do
      :restricted
    else
      parents =
        [refs["parent_conversation_id"], refs["origin_task_conversation_id"]]
        |> Enum.map(&text/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()

      {:ok, parents}
    end
  end

  # True when a Task's recorded origin is private.
  defp restricted_task_origin?(refs) do
    restricted_origin_chat?(origin_chat(refs)) or
      restricted_reply_source?(refs["task_reply_source"])
  end

  # The server-sealed `origin_chat`, or, for a Task written before it, the
  # chat facts some creators kept at the top level of `source_refs`.
  defp origin_chat(%{"origin_chat" => %{} = chat}), do: chat

  defp origin_chat(refs) do
    %{
      "provider" => refs["provider"],
      "conversation_kind" => refs["conversation_kind"],
      "connect_id" => refs["connect_id"],
      "scope_id" =>
        non_empty(
          text(refs["channel_id"]),
          non_empty(text(refs["channel"]), text(refs["chat_id"]))
        ),
      "chat_type" => non_empty(text(refs["chat_type"]), text(refs["channel_type"]))
    }
  end

  defp restricted_origin_chat?(chat) do
    provider = String.downcase(text(chat["provider"]))

    text(chat["conversation_kind"]) == "user_chat" or provider in @private_providers or
      String.downcase(text(chat["chat_type"])) in @private_origin_chat_types or
      private_scope_id?(text(chat["scope_id"]))
  end

  defp restricted_reply_source?(%{} = source),
    do: slack_private_channel?(text(source["channel"]))

  defp restricted_reply_source?(_source), do: false

  defp private_scope_id?(scope_id) do
    slack_private_channel?(scope_id) or String.starts_with?(scope_id, "c2c:") or
      String.starts_with?(scope_id, "user:")
  end

  # Slack DMs (`D*`) and multi-person DMs or legacy private groups (`G*`).
  defp slack_private_channel?(channel),
    do: String.starts_with?(channel, "D") or String.starts_with?(channel, "G")

  # ---------------------------------------------------------------------------
  # IM Mirror search (Slack, Feishu, Lark, QQ)
  # ---------------------------------------------------------------------------

  # Groups of one Tenant can share a Slack workspace or a Feishu/Lark/QQ app,
  # whose mirror is one index. Each distinct reader query runs once; its rows
  # are then filtered per Group and connect, and a message more than one Group
  # admits is kept for the lowest `group_id`. Each query asks for more rows
  # than the search returns, since private rows are dropped
  # afterwards.
  defp search_im_mirrors(tenant_id, selected, query, limit, deadline) do
    reader_limit = min(limit * 3, @max_mirror_rows)

    selected
    |> active_group_connects(deadline)
    |> Enum.flat_map(fn {group, connect} ->
      case mirror_query(tenant_id, connect, query, reader_limit) do
        {:ok, key, run} -> [{key, run, group, connect}]
        :skip -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.sort_by(&elem(&1, 0))
    |> SystemsClock.async_stream(
      fn {_key, [{_key2, run, _group, _connect} | _] = entries} ->
        case run.() do
          {:ok, page} -> mirror_hits(entries, List.wrap(page.messages))
          _unavailable -> []
        end
      end,
      max_concurrency: @mirror_concurrency,
      timeout: remaining_ms(deadline),
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, hits} -> hits
      {:exit, _reason} -> []
    end)
    |> Enum.sort_by(&{&1["group_id"], &1["hit_id"]})
    |> Enum.uniq_by(& &1["__message__"])
  end

  # Every selected Group's active IM connects, read at once; a QQ connect is
  # read in full here, since its mirror scope needs fields the public record
  # omits.
  defp active_group_connects(selected, deadline) do
    selected
    |> SystemsClock.async_stream(
      fn group ->
        case ProviderConnects.list_group_im_connects(group.group_id) do
          {:ok, connects} ->
            connects
            |> Enum.filter(&active_connect?/1)
            |> Enum.flat_map(&full_connect(group.group_id, &1))
            |> Enum.map(&{group, &1})

          _unavailable ->
            []
        end
      end,
      max_concurrency: @mirror_concurrency,
      timeout: remaining_ms(deadline),
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, pairs} -> pairs
      {:exit, _reason} -> []
    end)
  end

  defp full_connect(group_id, %{"provider" => "qq"} = connect) do
    case ProviderConnects.get_active_connect_by_id(group_id, text(connect["connect_id"]), "qq") do
      {:ok, full} -> [full]
      _gone -> []
    end
  end

  defp full_connect(_group_id, connect), do: [connect]

  defp active_connect?(connect) when is_map(connect) do
    is_nil(connect["disabled_at"]) and text(connect["connect_id"]) != ""
  end

  defp active_connect?(_connect), do: false

  # The reader query a connect needs, keyed by everything that query depends
  # on, so connects sharing one key share one call.
  defp mirror_query(tenant_id, %{"provider" => "slack"} = connect, query, limit) do
    reader = Reader.impl()
    workspace_id = text(connect["workspace_id"])

    with true <- SlackMessageMirror.enabled?() and is_atom(reader) and workspace_id != "",
         _ <- Code.ensure_loaded(reader),
         true <- function_exported?(reader, :search, 2),
         {:ok, parsed} <- SearchQuery.parse(query) do
      opts = slack_reader_opts(connect, parsed, limit)
      scope = %{"tenant_id" => tenant_id, "workspace_id" => workspace_id}
      {:ok, {:slack, workspace_id, opts[:channel_id]}, fn -> reader.search(scope, opts) end}
    else
      _ -> :skip
    end
  end

  defp mirror_query(tenant_id, %{"provider" => provider} = connect, query, limit)
       when provider in ["feishu", "lark"] do
    app_id = text(connect["app_id"])

    with {:ok, reader} <- feishu_or_lark_reader(provider),
         true <- app_id != "",
         {:ok, parsed} <- SearchQuery.parse(query, :feishu),
         opts = feishu_reader_opts(parsed, limit),
         true <- filtered?(parsed, opts) do
      scope = %{"tenant_id" => tenant_id, "apps" => %{app_id => 0}}
      {:ok, {provider, app_id}, fn -> reader.search_group_chats(scope, opts) end}
    else
      _ -> :skip
    end
  end

  defp mirror_query(_tenant_id, %{"provider" => "qq"} = connect, query, limit) do
    reader = SystemsRuntime.get_env(:salix_im, :qq_message_record_reader_mod)

    with true <- QQMessageRecord.enabled?() and is_atom(reader) and not is_nil(reader),
         {:ok, parsed} <- SearchQuery.parse(query, :feishu),
         opts = feishu_reader_opts(parsed, limit),
         true <- filtered?(parsed, opts) do
      scope = QQMessageRecord.scope(connect)
      {:ok, {:qq, scope}, fn -> reader.search(scope, opts) end}
    else
      _ -> :skip
    end
  end

  defp mirror_query(_tenant_id, _connect, _query, _limit), do: :skip

  # One query grammar for every IM mirror (`SearchQuery`, Feishu dialect for
  # Feishu, Lark and QQ). A query with no words and no filter would read the
  # newest messages of every chat.
  defp filtered?(parsed, opts) do
    parsed.clauses != [] or
      Enum.any?(
        [:chat_id, :actor_id, :after_us, :before_us, :has_file],
        &Keyword.has_key?(opts, &1)
      )
  end

  @doc false
  # The Feishu/Lark mirror reader options of `query`, as this module's own
  # Feishu and Lark mirror search builds them, or `:skip` when the query
  # parses to nothing that narrows a read.
  @spec feishu_lark_reader_opts(String.t(), pos_integer()) :: {:ok, keyword()} | :skip
  def feishu_lark_reader_opts(query, limit) do
    with {:ok, parsed} <- SearchQuery.parse(query, :feishu),
         opts = feishu_reader_opts(parsed, limit),
         true <- filtered?(parsed, opts) do
      {:ok, opts}
    else
      _ -> :skip
    end
  end

  defp feishu_reader_opts(parsed, limit) do
    [
      limit: limit,
      patterns: slack_patterns(parsed.clauses),
      exclude_patterns: Enum.map(parsed.exclude_terms, &like_pattern/1),
      actor_id: parsed.actor_id,
      chat_id: parsed.channel_id,
      after_us: date_us(parsed.after_date),
      before_us: date_us(parsed.before_date),
      has_file: parsed.has_file,
      sort_dir: :desc
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, false, "", []] end)
  end

  defp date_us(nil), do: nil

  defp date_us(%Date{} = date),
    do: (Date.to_gregorian_days(date) - Date.to_gregorian_days(~D[1970-01-01])) * 86_400_000_000

  # The rows of one reader query, filtered for each Group and connect that
  # shares it, in `group_id` order.
  defp mirror_hits(entries, messages) do
    entries
    |> Enum.sort_by(fn {_key, _run, group, connect} ->
      {group.group_id, text(connect["connect_id"])}
    end)
    |> Enum.flat_map(fn {key, _run, group, connect} ->
      connect_hits(key, group, connect, messages)
    end)
  end

  defp connect_hits({:slack, workspace_id, _channel}, group, connect, messages) do
    connect_id = text(connect["connect_id"])

    messages
    |> Enum.filter(fn msg ->
      ch = text(msg["channel"])
      ch != "" and not slack_private_channel?(ch) and routed_slack_channel?(connect, ch)
    end)
    |> Enum.map(fn msg ->
      ch = text(msg["channel"])
      ts = text(msg["ts"])
      thread_ts = non_empty(text(msg["thread_ts"]), ts)
      ts_us = slack_ts_to_us(ts)

      %{
        "hit_id" =>
          encode_hit_id(%{
            "k" => "slack",
            "g" => group.group_id,
            "cn" => connect_id,
            "ch" => ch,
            "th" => thread_ts
          }),
        "group_id" => group.group_id,
        "group_name" => group.name,
        "source" => "slack",
        "channel_id" => ch,
        "snippet" => truncate_snippet(text(msg["text"])),
        "timestamp" => iso8601_from_us(ts_us),
        "__sort_us__" => ts_us,
        "__message__" => {:slack, workspace_id, ch, ts}
      }
    end)
  end

  defp connect_hits({provider, _app_id}, group, connect, rows)
       when provider in ["feishu", "lark"] do
    connect_id = text(connect["connect_id"])

    rows
    |> Enum.filter(&group_chat_row?/1)
    |> Enum.map(fn row ->
      chat_id = text(row["chat_id"])
      ts_us = int_or_zero(row["create_time_us"])

      %{
        "hit_id" =>
          %{
            "k" => provider,
            "g" => group.group_id,
            "cn" => connect_id,
            "ch" => chat_id,
            "th" => text(row["thread_id"])
          }
          |> put_positive("t", ts_us)
          |> encode_hit_id(),
        "group_id" => group.group_id,
        "group_name" => group.name,
        "source" => provider,
        "chat_id" => chat_id,
        "snippet" => truncate_snippet(text(row["text"])),
        "timestamp" => iso8601_from_us(ts_us),
        "__sort_us__" => ts_us,
        "__message__" => {provider, chat_id, message_identity(row, ts_us)}
      }
    end)
  end

  defp connect_hits({:qq, scope}, group, connect, rows) do
    connect_id = text(connect["connect_id"])

    rows
    |> Enum.filter(fn row -> text(row["chat_id"]) != "" and not private_chat_row?(row) end)
    |> Enum.map(fn row ->
      chat_id = text(row["chat_id"])
      ts_us = int_or_zero(row["create_time_us"])

      %{
        "hit_id" =>
          %{"k" => "qq", "g" => group.group_id, "cn" => connect_id, "ch" => chat_id}
          |> put_positive("t", ts_us)
          |> encode_hit_id(),
        "group_id" => group.group_id,
        "group_name" => group.name,
        "source" => "qq",
        "chat_id" => chat_id,
        "snippet" => truncate_snippet(text(row["text"])),
        "timestamp" => iso8601_from_us(ts_us),
        "__sort_us__" => ts_us,
        "__message__" => {:qq, scope, chat_id, message_identity(row, ts_us)}
      }
    end)
  end

  defp message_identity(row, ts_us), do: non_empty(text(row["message_id"]), ts_us)

  # A Feishu/Lark row of a group chat: typed `group` or `topic_group`, or
  # untyped (a bot send, a history page) in a chat that
  # `search_group_chats` admitted by the types of its other rows.
  defp group_chat_row?(%{"chat_type" => type, "chat_id" => chat_id})
       when is_binary(type) and is_binary(chat_id) do
    text(chat_id) != "" and String.downcase(text(type)) in ["", "group", "topic_group"]
  end

  defp group_chat_row?(_row), do: false

  # A QQ 1:1 chat by the provider's own chat type (`c2c`).
  defp private_chat_row?(row),
    do: String.downcase(text(row["chat_type"])) in @private_chat_types

  # ---------------------------------------------------------------------------
  # Read execution (live re-authorization + non-DM re-check)
  # ---------------------------------------------------------------------------

  defp read_located(_tenant_id, target, %{"k" => "conversation", "c" => conv_id} = loc, limit) do
    with {:ok, record} <- admissible_task_conversation(target, conv_id),
         {:ok, raw_messages} <- read_task_messages(target.group_id, conv_id, loc["seq"], limit) do
      messages =
        raw_messages
        |> List.wrap()
        |> Enum.map(fn msg ->
          %{
            "message_id" => msg["message_id"] || msg["id"],
            "seq" => msg["seq"],
            "sender" => msg["role_label"] || msg["sender_name"] || msg["actor_id"] || msg["role"],
            "text" => SalixIM.ConversationMessage.visible_text(msg),
            "created_at" => msg["created_at"]
          }
        end)

      {:ok,
       %{
         "group_id" => target.group_id,
         "group_name" => target.name,
         "source" => "task_conversation",
         "conversation_id" => conv_id,
         "title" => record["title"],
         "status" => record["status"],
         "messages" => messages
       }}
    else
      _ -> {:error, :conversation_not_accessible}
    end
  end

  defp read_located(
         tenant_id,
         target,
         %{"k" => "slack", "cn" => connect_id, "ch" => channel} = loc,
         limit
       ) do
    reader = Reader.impl()
    thread_ts = text(loc["th"])

    with false <- slack_private_channel?(channel),
         {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(target.group_id, connect_id, "slack"),
         true <- routed_slack_channel?(connect, channel),
         true <- SlackMessageMirror.enabled?() and is_atom(reader),
         _ <- Code.ensure_loaded(reader),
         {:ok, page} <- read_slack_mirror(reader, tenant_id, connect, channel, thread_ts, limit) do
      messages =
        page.messages
        |> List.wrap()
        |> Enum.map(fn msg ->
          %{
            "ts" => msg["ts"],
            "user" => msg["user"],
            "text" => msg["text"]
          }
        end)

      {:ok,
       %{
         "group_id" => target.group_id,
         "group_name" => target.name,
         "source" => "slack",
         "channel_id" => channel,
         "thread_ts" => if(thread_ts == "", do: nil, else: thread_ts),
         "messages" => messages
       }}
    else
      _ -> {:error, :conversation_not_accessible}
    end
  end

  defp read_located(
         tenant_id,
         target,
         %{"k" => provider, "cn" => connect_id, "ch" => chat_id} = loc,
         limit
       )
       when provider in ["feishu", "lark"] do
    thread_id = text(loc["th"])

    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(target.group_id, connect_id, provider),
         {:ok, reader} <- feishu_or_lark_reader(provider),
         app_id = text(connect["app_id"]),
         true <- app_id != "",
         {opts, newest_first?} = chat_window(chat_id, thread_id, loc["t"], limit),
         {:ok, page} <-
           reader.search_group_chats(%{"tenant_id" => tenant_id, "apps" => %{app_id => 0}}, opts) do
      rows =
        if newest_first?,
          do: Enum.reverse(List.wrap(page.messages)),
          else: List.wrap(page.messages)

      # No row: the window is empty or the chat is not a proven group chat.
      if rows == [] or not Enum.all?(rows, &group_chat_row?/1) do
        {:error, :conversation_not_accessible}
      else
        messages =
          Enum.map(rows, fn row ->
            %{
              "message_id" => row["message_id"],
              "sender" => non_empty(text(row["actor_label"]), text(row["actor_id"])),
              "text" => row["text"],
              "timestamp" => iso8601_from_us(int_or_zero(row["create_time_us"]))
            }
          end)

        {:ok,
         %{
           "group_id" => target.group_id,
           "group_name" => target.name,
           "source" => provider,
           "chat_id" => chat_id,
           "messages" => messages
         }}
      end
    else
      _ -> {:error, :conversation_not_accessible}
    end
  end

  defp read_located(
         _tenant_id,
         target,
         %{"k" => "qq", "cn" => connect_id, "ch" => chat_id} = loc,
         limit
       ) do
    reader = SystemsRuntime.get_env(:salix_im, :qq_message_record_reader_mod)

    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(target.group_id, connect_id, "qq"),
         true <- QQMessageRecord.enabled?() and is_atom(reader) and not is_nil(reader),
         {opts, _newest_first} = chat_window(chat_id, "", loc["t"], limit),
         {:ok, page} <- reader.search(QQMessageRecord.scope(connect), opts),
         rows = List.wrap(page.messages),
         false <- Enum.any?(rows, &private_chat_row?/1) do
      messages =
        rows
        |> Enum.reverse()
        |> Enum.map(fn row ->
          %{
            "message_id" => row["message_id"],
            "sender" => non_empty(text(row["actor_label"]), text(row["actor_id"])),
            "text" => row["text"],
            "timestamp" => iso8601_from_us(int_or_zero(row["create_time_us"]))
          }
        end)

      {:ok,
       %{
         "group_id" => target.group_id,
         "group_name" => target.name,
         "source" => "qq",
         "chat_id" => chat_id,
         "messages" => messages
       }}
    else
      _ -> {:error, :conversation_not_accessible}
    end
  end

  defp read_located(_tenant_id, _target, _locator, _limit), do: {:error, :invalid_hit_id}

  # A Task hit on a Message reads the page around it; a title hit reads the
  # newest Messages.
  defp read_task_messages(group_id, conv_id, seq, limit) when is_integer(seq) and seq > 0 do
    case Conversations.list_group_conversation_message_page(group_id, conv_id,
           around: seq,
           limit: limit
         ) do
      {:ok, %{"messages" => messages}} -> {:ok, messages}
      {:error, :not_found} -> read_task_messages(group_id, conv_id, nil, limit)
      {:error, _} = error -> error
    end
  end

  defp read_task_messages(group_id, conv_id, _seq, limit),
    do: Conversations.list_group_conversation_messages(group_id, conv_id, tail: limit)

  # The reader options for a Feishu/Lark/QQ chat read and whether the reader
  # returns them newest first. A thread reads from its start. In a whole chat a
  # hit's time anchors the window on it, with the minute after it; without one
  # the chat reads its newest messages.
  defp chat_window(chat_id, thread_id, anchor_us, limit) do
    cond do
      thread_id != "" ->
        {[limit: limit, chat_id: chat_id, thread_id: thread_id, sort_dir: :asc], false}

      is_integer(anchor_us) and anchor_us > 0 ->
        {[
           limit: limit,
           chat_id: chat_id,
           before_us: anchor_us + @read_after_hit_us,
           sort_dir: :desc
         ], true}

      true ->
        {[limit: limit, chat_id: chat_id, sort_dir: :desc], true}
    end
  end

  defp read_slack_mirror(reader, tenant_id, connect, channel, thread_ts, limit) do
    scope = %{
      "tenant_id" => tenant_id,
      "workspace_id" => text(connect["workspace_id"]),
      "channel_id" => channel
    }

    cond do
      thread_ts != "" and function_exported?(reader, :replies, 3) ->
        reader.replies(scope, thread_ts, limit: limit)

      function_exported?(reader, :history, 2) ->
        reader.history(scope, limit: limit)

      true ->
        {:error, :search_unavailable}
    end
  end

  defp routed_slack_channel?(connect, channel_id) do
    approved = text(connect["approved_channel_id"])
    approved == "" or approved == channel_id
  end

  defp slack_reader_opts(connect, parsed, limit) do
    channel_id = non_empty(text(parsed.channel_id), text(connect["approved_channel_id"]))

    [
      limit: limit,
      patterns: slack_patterns(parsed.clauses),
      exclude_patterns: Enum.map(parsed.exclude_terms, &like_pattern/1),
      channel_id: if(channel_id == "", do: nil, else: channel_id),
      sort_dir: :desc
    ]
    |> Enum.reject(fn {_k, v} -> v in [nil, [], ""] end)
  end

  defp slack_patterns([terms]), do: Enum.map(terms, &like_pattern/1)

  defp slack_patterns(clauses),
    do: Enum.map(clauses, fn terms -> Enum.map(terms, &like_pattern/1) end)

  defp feishu_or_lark_reader("feishu") do
    reader = SystemsRuntime.get_env(:salix_im, :feishu_mirror_reader_mod)

    if FeishuMessageMirror.enabled?() and is_atom(reader) and not is_nil(reader),
      do: {:ok, reader},
      else: {:error, :unavailable}
  end

  defp feishu_or_lark_reader("lark") do
    case LarkMessageRecord.reader() do
      nil -> {:error, :unavailable}
      reader -> {:ok, reader}
    end
  end

  # ---------------------------------------------------------------------------
  # Validation & formatting helpers
  # ---------------------------------------------------------------------------

  defp ensure_configured([]), do: {:error, :no_authorized_groups}
  defp ensure_configured(_groups), do: :ok

  defp select_groups(authorized, args) do
    case value(args, "group_ids") do
      nil ->
        {:ok, authorized}

      [] ->
        {:ok, authorized}

      ids when is_list(ids) ->
        wanted =
          ids
          |> Enum.filter(&is_binary/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        by_id = Map.new(authorized, &{&1.group_id, &1})

        if wanted != [] and length(wanted) == length(ids) and
             Enum.all?(wanted, &Map.has_key?(by_id, &1)) do
          {:ok, Enum.map(wanted, &Map.fetch!(by_id, &1))}
        else
          {:error, :unauthorized_group}
        end

      _invalid ->
        {:error, :invalid_group_ids}
    end
  end

  defp find_authorized_group(authorized, group_id) when is_binary(group_id) do
    case Enum.find(authorized, &(&1.group_id == group_id)) do
      %{} = group -> {:ok, group}
      nil -> {:error, :unauthorized_group}
    end
  end

  defp find_authorized_group(_authorized, _group_id), do: {:error, :unauthorized_group}

  defp validate_query(args) do
    q = text(value(args, "query"))

    cond do
      q == "" -> {:error, :query_required}
      byte_size(q) > @max_query_bytes -> {:error, :query_too_long}
      true -> {:ok, q}
    end
  end

  defp validate_limit(args, default, max_val) do
    case value(args, "limit") do
      nil -> {:ok, default}
      n when is_integer(n) and n > 0 -> {:ok, min(n, max_val)}
      _invalid -> {:error, :invalid_limit}
    end
  end

  @doc false
  def encode_hit_id(map) when is_map(map) do
    @hit_prefix <> Base.url_encode64(Jason.encode!(map), padding: false)
  end

  @doc false
  def decode_hit_id(@hit_prefix <> encoded) do
    with {:ok, raw} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{"k" => kind, "g" => group_id} = map}
         when is_binary(kind) and is_binary(group_id) <- Jason.decode(raw) do
      {:ok, map}
    else
      _ -> {:error, :invalid_hit_id}
    end
  end

  def decode_hit_id(_other), do: {:error, :invalid_hit_id}

  defp like_pattern(term) do
    "%" <>
      (term
       |> String.replace("\\", "\\\\")
       |> String.replace("%", "\\%")
       |> String.replace("_", "\\_")) <> "%"
  end

  defp group_name(group) do
    non_empty(text(group["name"]), text(group["group_id"]))
  end

  defp task_hit_snippet(hit) do
    content_snippet = get_in(hit, ["content_match", "snippet"])

    truncate_snippet(
      non_empty(text(content_snippet), text(hit["snippet"] || hit["matched_text"]))
    )
  end

  defp truncate_snippet(str) when byte_size(str) <= 320, do: str
  defp truncate_snippet(str), do: String.slice(str, 0, 240) <> "…"

  defp conversation_timestamp_us(record, hit) do
    cond do
      is_integer(record["updated_at"]) and record["updated_at"] > 10_000_000_000_000 ->
        record["updated_at"]

      is_integer(record["updated_at"]) and record["updated_at"] > 1_000_000_000_000 ->
        record["updated_at"] * 1_000

      is_integer(record["updated_at"]) and record["updated_at"] > 0 ->
        record["updated_at"] * 1_000_000

      is_integer(hit["updated_at_us"]) and hit["updated_at_us"] > 0 ->
        hit["updated_at_us"]

      true ->
        0
    end
  end

  defp slack_ts_to_us(ts) do
    case SalixIM.SlackMessageMirror.Row.slack_ts_micros(ts) do
      {:ok, us} -> us
      _ -> 0
    end
  end

  defp iso8601_from_us(us) when is_integer(us) and us > 0 do
    case DateTime.from_unix(us, :microsecond) do
      {:ok, dt} -> DateTime.to_iso8601(dt)
      _ -> nil
    end
  end

  defp iso8601_from_us(_), do: nil

  defp hit_sort_key(hit), do: {int_or_zero(hit["__sort_us__"]), text(hit["hit_id"])}

  defp put_positive(map, key, value) when is_integer(value) and value > 0,
    do: Map.put(map, key, value)

  defp put_positive(map, _key, _value), do: map

  defp int_or_zero(n) when is_integer(n) and n >= 0, do: n
  defp int_or_zero(_), do: 0

  defp value(map, key), do: Map.get(map, key, Map.get(map, String.to_atom(key)))

  defp non_empty("", fallback), do: fallback
  defp non_empty(val, _fallback), do: val

  defp text(nil), do: ""
  defp text(val) when is_binary(val), do: String.trim(val)
  defp text(val), do: val |> to_string() |> String.trim()
end
