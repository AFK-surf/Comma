defmodule SalixIM.CxoTaskSearch do
  @moduledoc """
  CXO global read of Task conversations: the tenant's `"cxo"` Group searches,
  reads and lists the Tasks of every Group of its CXO global read targets
  (`SalixStore.CxoReadTargets`), without the 64-Group `search_group_ids`
  bound of `SalixIM.GroupConversationSearch`.

  Every call checks again, before it reads anything:

    * the caller Group is a `"cxo"` Group with `cxo_global_read: true`
      (a target row left while the flag is false gives nothing);
    * each Group read has a target row of the caller's tenant, and the Group
      still exists in that tenant.

  The agent tools (`SalixAgent.Tools.CxoTaskSearch`) also require that every
  request of the turn is a supervisor's, as for `group.*`.

  Nothing from before a target's `visible_from` is returned: a Message hit
  needs a Message created at or after it, a title hit a Task created at or
  after it, and the title of an older Task is left out. A read drops every
  Message created before it, also inside the window around a newer hit. A
  Message with no creation time is dropped.

  A Task of a `privacy` Group's chat (`Conversations.privacy_task?/1`), a
  cross-Swarm ask's Task (`Conversations.cross_swarm_ask_task?/1`), a group
  triage investigation's Task (`Conversations.group_triage_task?/1`) or a
  Collaborative Task is never returned. A Task made from a private chat (a
  Router `user_chat`, a `p2p` chat), or created from one, is returned only
  for a `team_workspace` target: Team Workspace Tasks are made that way. A
  `standard_swarm` target keeps the origin rules of `GroupConversationSearch`
  until the people of a Swarm's private chats are told of the CXO global
  read. Search, read and the window listing apply the same rules.

  The Task-search projection (`SalixStore.ConversationSearch`) answers every
  search and listing in one query, whatever the number of targets; without a
  ready projection they fail (`:search_unavailable`).
  """

  alias SalixIM.{Conversations, GroupConversationSearch, GroupDirectory}
  alias SalixStore.{ConversationSearch, CxoReadTargets, Ids}

  @hit_prefix "cxo1."
  @cursor_prefix "cxow1."
  @default_limit 20
  @max_limit 50
  @default_read_limit 30
  @max_read_limit 50
  @default_window_limit 50
  @max_window_limit 100
  @max_window_ms 31 * 24 * 60 * 60 * 1000
  @max_query_bytes 500

  @doc """
  Searches the Task conversations of the caller's CXO global read targets.
  `args`: `"query"`, optional `"limit"` (default #{@default_limit}, at most
  #{@max_limit}) and `"group_ids"` (only these targets).
  """
  @spec search(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def search(caller_group_id, args) when is_binary(caller_group_id) and is_map(args) do
    with {:ok, query} <- validate_query(args),
         {:ok, limit} <- validate_limit(args, @default_limit, @max_limit),
         {:ok, scope} <- scope(caller_group_id),
         {:ok, group_filter} <- group_filter(scope, value(args, "group_ids")),
         {:ok, rows} <- search_index(scope, query, limit, group_filter) do
      targets = targets_of(scope, rows)

      hits =
        rows
        |> Enum.reduce_while({[], %{}}, fn row, {hits, names} ->
          if length(hits) >= limit,
            do: {:halt, {hits, names}},
            else: {:cont, add_hit(scope, targets, row, hits, names)}
        end)
        |> elem(0)
        |> Enum.reverse()

      {:ok, %{"query" => query, "hits" => hits}}
    end
  end

  def search(_caller_group_id, _args), do: {:error, :invalid_arguments}

  @doc """
  Reads a bounded window of one Task for a `hit_id` of `search/2` or
  `list_window/2`, checking the caller and the target again. `args`:
  `"hit_id"`, optional `"limit"` (default #{@default_read_limit}, at most
  #{@max_read_limit}).
  """
  @spec read(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def read(caller_group_id, args) when is_binary(caller_group_id) and is_map(args) do
    with {:ok, locator} <- decode_hit_id(value(args, "hit_id")),
         {:ok, limit} <- validate_limit(args, @default_read_limit, @max_read_limit),
         {:ok, scope} <- scope(caller_group_id),
         {:ok, target} <- target(scope, locator["g"]),
         {:ok, name} <- group_name(scope, target.group_id),
         {:ok, record} <- admissible_task(target, locator["c"]),
         {:ok, raw} <- read_task_messages(target.group_id, locator["c"], locator["seq"], limit) do
      visible_us = visible_us(target)

      messages =
        raw
        |> List.wrap()
        |> Enum.filter(&visible?(created_at_us(&1["created_at"]), visible_us))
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
         "group_name" => name,
         "target_kind" => target.target_kind,
         "source" => "task_conversation",
         "conversation_id" => locator["c"],
         "title" => task_title(record, visible_us),
         "status" => record["status"],
         "messages" => messages
       }}
    else
      {:error, reason}
      when reason in [:cxo_global_read_off, :invalid_hit_id, :invalid_limit, :unauthorized_group] ->
        {:error, reason}

      _ ->
        {:error, :conversation_not_accessible}
    end
  end

  def read(_caller_group_id, _args), do: {:error, :invalid_arguments}

  @doc """
  One page of the Tasks of the caller's targets with a Message created in
  `[since, until)` (and at or after the target's `visible_from`), in
  `(group_id, conversation_id)` order. `args`: `"since"` and `"until"`
  (ISO 8601 or Unix milliseconds, at most 31 days apart), optional `"limit"`
  (default #{@default_window_limit}, at most #{@max_window_limit}),
  `"cursor"` (the `"next_cursor"` of the page before, for the same window)
  and `"group_ids"`. Each Task carries a `hit_id` for `read/2`.
  """
  @spec list_window(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def list_window(caller_group_id, args) when is_binary(caller_group_id) and is_map(args) do
    with {:ok, since_ms, until_ms} <- validate_window(args),
         {:ok, limit} <- validate_limit(args, @default_window_limit, @max_window_limit),
         {:ok, after_key} <- decode_cursor(value(args, "cursor"), since_ms, until_ms),
         {:ok, scope} <- scope(caller_group_id),
         {:ok, group_filter} <- group_filter(scope, value(args, "group_ids")),
         {:ok, %{entries: entries, next: next}} <-
           window_index(scope, since_ms, until_ms, limit, after_key, group_filter) do
      {tasks, _names} =
        entries
        |> Enum.filter(&listable?/1)
        |> Enum.map_reduce(%{}, fn entry, names ->
          {name, names} = cached_name(scope, entry["group_id"], names)

          task =
            entry
            |> Map.put("group_name", name)
            |> Map.put(
              "hit_id",
              encode_hit_id(%{
                "k" => "cxo_task",
                "g" => entry["group_id"],
                "c" => entry["conversation_id"]
              })
            )

          {task, names}
        end)

      {:ok,
       %{
         "since" => iso8601_from_ms(since_ms),
         "until" => iso8601_from_ms(until_ms),
         "tasks" => Enum.reject(tasks, &is_nil(&1["group_name"])),
         "next_cursor" => next && encode_cursor(next, since_ms, until_ms)
       }}
    end
  end

  def list_window(_caller_group_id, _args), do: {:error, :invalid_arguments}

  # ---------------------------------------------------------------------------
  # Gates
  # ---------------------------------------------------------------------------

  @doc false
  # `{:ok, %{tenant_id, group_id}}` while `caller_group_id` is a `"cxo"`
  # Group with `cxo_global_read: true`, for `SalixIM.CxoImMirrorSearch`.
  def caller_scope(caller_group_id), do: scope(caller_group_id)

  @doc false
  # The `group_ids` argument checked against the caller's targets, for
  # `SalixIM.CxoImMirrorSearch`: `{:ok, nil}` when absent.
  def target_filter(scope, ids), do: group_filter(scope, ids)

  # The caller must be a `"cxo"` Group whose `cxo_global_read` is on now.
  defp scope(caller_group_id) do
    with {:ok, caller} <- GroupDirectory.get_group(String.trim(caller_group_id)),
         "cxo" <- caller["project_kind"],
         true <- caller["cxo_global_read"] == true,
         tenant_id when is_binary(tenant_id) <- caller["tenant_id"],
         true <- Ids.valid_group_id_for_tenant?(caller["group_id"], tenant_id) do
      {:ok, %{tenant_id: tenant_id, group_id: caller["group_id"]}}
    else
      _off -> {:error, :cxo_global_read_off}
    end
  end

  defp target(scope, group_id) when is_binary(group_id) do
    with true <- Ids.valid_group_id_for_tenant?(group_id, scope.tenant_id),
         {:ok, %{^group_id => target}} <- CxoReadTargets.get_many(scope.tenant_id, [group_id]) do
      {:ok, target}
    else
      _none -> {:error, :unauthorized_group}
    end
  end

  defp target(_scope, _group_id), do: {:error, :unauthorized_group}

  defp group_filter(_scope, nil), do: {:ok, nil}
  defp group_filter(_scope, []), do: {:ok, nil}

  defp group_filter(scope, ids) when is_list(ids) and length(ids) <= 500 do
    wanted = ids |> Enum.filter(&is_binary/1) |> Enum.map(&String.trim/1) |> Enum.uniq()

    with true <- length(wanted) == length(ids) and Enum.all?(wanted, &(&1 != "")),
         true <- Enum.all?(wanted, &Ids.valid_group_id_for_tenant?(&1, scope.tenant_id)),
         {:ok, found} <- CxoReadTargets.get_many(scope.tenant_id, wanted),
         true <- map_size(found) == length(wanted) do
      {:ok, wanted}
    else
      _ -> {:error, :unauthorized_group}
    end
  end

  defp group_filter(_scope, _ids), do: {:error, :invalid_group_ids}

  # A Task of the target Group that is no privacy chat's Task and no
  # Collaborative Task. A Team Workspace's Tasks are made from its owner's
  # private chat with the Router, so its target admits them. Any other target
  # (a `"standard"` Swarm) keeps the cross-Group origin rules of
  # `GroupConversationSearch`: a Task from a private chat, or created from
  # one, is left out until its people are told of the CXO global read.
  defp admissible_task(%{group_id: group_id, target_kind: "team_workspace"}, conversation_id)
       when is_binary(conversation_id) do
    with {:ok, record} <- Conversations.get_group_conversation_record(group_id, conversation_id),
         "agent_task" <- record["kind"] || record["conversation_kind"],
         false <- Conversations.privacy_task?(record),
         false <- Conversations.cross_swarm_ask_task?(record),
         false <- Conversations.group_triage_task?(record),
         false <- Conversations.collaboration_task?(record) do
      {:ok, record}
    else
      _ -> {:error, :conversation_not_accessible}
    end
  end

  defp admissible_task(%{group_id: group_id}, conversation_id) when is_binary(conversation_id) do
    with {:ok, record} <- GroupConversationSearch.admissible_task(group_id, conversation_id),
         false <- Conversations.collaboration_task?(record) do
      {:ok, record}
    else
      _ -> {:error, :conversation_not_accessible}
    end
  end

  defp admissible_task(_target, _conversation_id), do: {:error, :conversation_not_accessible}

  defp listable?(entry) do
    target = %{group_id: entry["group_id"], target_kind: entry["target_kind"]}
    match?({:ok, _record}, admissible_task(target, entry["conversation_id"]))
  end

  # ---------------------------------------------------------------------------
  # Search
  # ---------------------------------------------------------------------------

  defp search_index(scope, query, limit, group_filter) do
    opts = if group_filter, do: [limit: limit, group_ids: group_filter], else: [limit: limit]

    case ConversationSearch.search_cxo_targets(scope.tenant_id, query, opts) do
      {:ok, rows} -> {:ok, rows}
      {:error, :invalid} -> {:error, :invalid_query}
      {:error, _} -> {:error, :search_unavailable}
    end
  end

  # The target rows of the Groups the hits name, read at once: a hit whose
  # target is gone since the index query is dropped.
  defp targets_of(_scope, []), do: %{}

  defp targets_of(scope, rows) do
    ids = rows |> Enum.map(& &1["group_id"]) |> Enum.uniq()

    case CxoReadTargets.get_many(scope.tenant_id, ids) do
      {:ok, targets} -> targets
      {:error, _} -> %{}
    end
  end

  defp add_hit(scope, targets, row, hits, names) do
    group_id = row["group_id"]

    case Map.get(targets, group_id) do
      %{} = target ->
        case cached_name(scope, group_id, names) do
          {name, names} when is_binary(name) ->
            case hit(target, name, row) do
              {:ok, hit} -> {[hit | hits], names}
              :excluded -> {hits, names}
            end

          {nil, names} ->
            {hits, names}
        end

      nil ->
        {hits, names}
    end
  end

  defp hit(target, name, row) do
    conversation_id = row["conversation_id"]
    visible_us = visible_us(target)

    with {:ok, record} <- admissible_task(target, conversation_id),
         true <- row["matched_field"] != "title" or task_visible?(record, visible_us) do
      locator =
        %{"k" => "cxo_task", "g" => target.group_id, "c" => conversation_id}
        |> put_positive("seq", row["message_seq"])

      {:ok,
       %{
         "hit_id" => encode_hit_id(locator),
         "group_id" => target.group_id,
         "group_name" => name,
         "target_kind" => target.target_kind,
         "source" => "task_conversation",
         "conversation_id" => conversation_id,
         "title" => task_title(record, visible_us),
         "matched_field" => row["matched_field"],
         "snippet" => snippet(row),
         "timestamp" => iso8601_from_us(row["updated_at_us"])
       }}
    else
      _ -> :excluded
    end
  end

  defp window_index(scope, since_ms, until_ms, limit, after_key, group_filter) do
    opts =
      [limit: limit]
      |> then(&if(after_key, do: Keyword.put(&1, :after, after_key), else: &1))
      |> then(&if(group_filter, do: Keyword.put(&1, :group_ids, group_filter), else: &1))

    case ConversationSearch.cxo_window(scope.tenant_id, since_ms, until_ms, opts) do
      {:ok, page} -> {:ok, page}
      {:error, :invalid} -> {:error, :invalid_window}
      {:error, _} -> {:error, :search_unavailable}
    end
  end

  # ---------------------------------------------------------------------------
  # Read
  # ---------------------------------------------------------------------------

  # A Message hit reads the page around it; a title hit or a listed Task reads
  # the newest Messages.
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

  # ---------------------------------------------------------------------------
  # visible_from
  # ---------------------------------------------------------------------------

  defp visible_us(%{visible_from: %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)

  defp visible?(at_us, visible_us) when is_integer(at_us), do: at_us >= visible_us
  defp visible?(_at_us, _visible_us), do: false

  defp task_visible?(record, visible_us),
    do: visible?(created_at_us(record["created_at"]), visible_us)

  # The title of a Task created before `visible_from` is older than the
  # switch and is left out.
  defp task_title(record, visible_us) do
    if task_visible?(record, visible_us), do: record["title"], else: nil
  end

  defp created_at_us(value) do
    case ConversationSearch.epoch_ms(value) do
      nil -> nil
      ms -> ms * 1_000
    end
  end

  # ---------------------------------------------------------------------------
  # Arguments and encoding
  # ---------------------------------------------------------------------------

  defp group_name(scope, group_id) do
    case GroupDirectory.get_group(group_id, scope.tenant_id) do
      {:ok, group} -> {:ok, non_empty(text(group["name"]), group_id)}
      _gone -> {:error, :conversation_not_accessible}
    end
  end

  defp cached_name(scope, group_id, names) do
    case Map.fetch(names, group_id) do
      {:ok, name} ->
        {name, names}

      :error ->
        name =
          case group_name(scope, group_id) do
            {:ok, name} -> name
            _gone -> nil
          end

        {name, Map.put(names, group_id, name)}
    end
  end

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

  defp validate_window(args) do
    with {:ok, since_ms} <- time_ms(value(args, "since")),
         {:ok, until_ms} <- time_ms(value(args, "until")),
         true <- until_ms > since_ms and until_ms - since_ms <= @max_window_ms do
      {:ok, since_ms, until_ms}
    else
      _ -> {:error, :invalid_window}
    end
  end

  defp time_ms(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp time_ms(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, at, _offset} -> {:ok, DateTime.to_unix(at, :millisecond)}
      _ -> :error
    end
  end

  defp time_ms(_value), do: :error

  @doc false
  def encode_hit_id(map) when is_map(map),
    do: @hit_prefix <> Base.url_encode64(Jason.encode!(map), padding: false)

  @doc false
  def decode_hit_id(@hit_prefix <> encoded) do
    with {:ok, raw} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{"k" => "cxo_task", "g" => group_id, "c" => conv_id} = map}
         when is_binary(group_id) and is_binary(conv_id) <- Jason.decode(raw) do
      {:ok, map}
    else
      _ -> {:error, :invalid_hit_id}
    end
  end

  def decode_hit_id(_other), do: {:error, :invalid_hit_id}

  defp encode_cursor({group_id, conversation_id}, since_ms, until_ms) do
    @cursor_prefix <>
      Base.url_encode64(Jason.encode!([group_id, conversation_id, since_ms, until_ms]),
        padding: false
      )
  end

  # A cursor continues only the window it was made for.
  defp decode_cursor(nil, _since_ms, _until_ms), do: {:ok, nil}
  defp decode_cursor("", _since_ms, _until_ms), do: {:ok, nil}

  defp decode_cursor(@cursor_prefix <> encoded, since_ms, until_ms) do
    with {:ok, raw} <- Base.url_decode64(encoded, padding: false),
         {:ok, [group_id, conversation_id, ^since_ms, ^until_ms]}
         when is_binary(group_id) and is_binary(conversation_id) <- Jason.decode(raw) do
      {:ok, {group_id, conversation_id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode_cursor(_cursor, _since_ms, _until_ms), do: {:error, :invalid_cursor}

  defp snippet(hit) do
    content_snippet = get_in(hit, ["content_match", "snippet"])
    str = non_empty(text(content_snippet), text(hit["snippet"]))
    if byte_size(str) <= 320, do: str, else: String.slice(str, 0, 240) <> "…"
  end

  defp iso8601_from_us(us) when is_integer(us) and us > 0 do
    case DateTime.from_unix(us, :microsecond) do
      {:ok, dt} -> DateTime.to_iso8601(dt)
      _ -> nil
    end
  end

  defp iso8601_from_us(_us), do: nil

  defp iso8601_from_ms(ms), do: iso8601_from_us(ms * 1_000)

  defp put_positive(map, key, value) when is_integer(value) and value > 0,
    do: Map.put(map, key, value)

  defp put_positive(map, _key, _value), do: map

  defp value(map, key), do: Map.get(map, key, Map.get(map, String.to_atom(key)))

  defp non_empty("", fallback), do: fallback
  defp non_empty(val, _fallback), do: val

  defp text(nil), do: ""
  defp text(val) when is_binary(val), do: String.trim(val)
  defp text(val), do: val |> to_string() |> String.trim()
end
