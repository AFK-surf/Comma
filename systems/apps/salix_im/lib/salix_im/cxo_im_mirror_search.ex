defmodule SalixIM.CxoImMirrorSearch do
  @moduledoc """
  CXO global read of the Feishu and Lark message mirrors: the tenant's
  `"cxo"` Group searches the group chats of the bots of every
  `standard_swarm` target (`SalixStore.CxoReadTargets`) and reads a window
  around a hit, without the 64-Group `search_group_ids` bound of
  `SalixIM.GroupConversationSearch`.

  Every call checks again, before it reads anything:

    * the caller Group is a `"cxo"` Group with `cxo_global_read: true`
      (`SalixIM.CxoTaskSearch.caller_scope/1`);
    * each Group read has a `standard_swarm` target row of the caller's
      tenant, still exists in that tenant, and is no `"privacy"` or `"cxo"`
      Group;
    * the connect of a read is an active Feishu or Lark connect of that
      Group, with its app.

  The agent tools (`SalixAgent.Tools.CxoTaskSearch`) also require that every
  request of the turn is a supervisor's.

  ## One mirror query per provider

  The targets are read in one query, then their connects (at most
  eight Groups at a time, under the search deadline). All apps of one provider
  go into one mirror query (`search_group_chats/2` of the Feishu mirror reader
  and of the Lark record reader), so a search sends at most one query to
  each, whatever the number of targets. A message is shown once, for the
  lowest `group_id` whose target admits it.

  ## No retroactive reading

  Each app carries the earliest `visible_from` of the targets that connect
  it, and the mirror query drops older rows; a row is then given to a target
  only at or after that target's own `visible_from`. A read asks the mirror
  for rows at or after the target's `visible_from` and drops older ones
  again, also inside the window around a newer hit. A row without a creation
  time is dropped.

  ## Group chats only

  `admissible_chat_row?/1` is the one place that decides which chats this
  path reads, together with the chat-type evidence of the mirror query. A
  department bot's private (`p2p`) chats are left out until the people of
  those chats are told of the CXO global read, as `standard_swarm` Task
  origins are in `SalixIM.CxoTaskSearch`.
  """

  alias SalixIM.{CxoTaskSearch, FeishuMessageMirror, GroupConversationSearch, GroupDirectory}
  alias SalixIM.{LarkMessageRecord, ProviderConnects}
  alias SalixStore.{CxoReadTargets, Ids}

  @hit_prefix "cxoim1."
  @providers ["feishu", "lark"]
  @target_kind "standard_swarm"
  @excluded_project_kinds ["privacy", "cxo"]
  @group_chat_types ["group", "topic_group"]
  @default_limit 20
  @max_limit 50
  @default_read_limit 30
  @max_read_limit 50
  @max_query_bytes 500
  @max_mirror_rows 100
  @search_deadline_ms 8_000
  @connect_concurrency 8
  # A read anchored on a hit also takes the replies of the minute after it.
  @read_after_hit_us 60_000_000

  @doc """
  Searches the Feishu and Lark group chats of the caller's `standard_swarm`
  targets. `args`: `"query"`, optional `"limit"` (default #{@default_limit},
  at most #{@max_limit}) and `"group_ids"` (only these targets).
  """
  @spec search(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def search(caller_group_id, args) when is_binary(caller_group_id) and is_map(args) do
    with {:ok, query} <- validate_query(args),
         {:ok, limit} <- validate_limit(args, @default_limit, @max_limit),
         {:ok, scope} <- CxoTaskSearch.caller_scope(caller_group_id),
         {:ok, group_filter} <- CxoTaskSearch.target_filter(scope, value(args, "group_ids")),
         {:ok, targets} <- swarm_targets(scope, group_filter) do
      deadline = SystemsClock.monotonic_time(:millisecond) + @search_deadline_ms

      case GroupConversationSearch.feishu_lark_reader_opts(
             query,
             min(limit * 3, @max_mirror_rows)
           ) do
        {:ok, opts} ->
          with {:ok, hits} <- search_targets(scope, targets, opts, limit, deadline) do
            {:ok, %{"query" => query, "hits" => hits}}
          end

        :skip ->
          {:ok, %{"query" => query, "hits" => []}}
      end
    end
  end

  def search(_caller_group_id, _args), do: {:error, :invalid_arguments}

  @doc """
  Reads a bounded window of one group chat for a `hit_id` of `search/2`,
  checking the caller, the target and the connect again. `args`: `"hit_id"`,
  optional `"limit"` (default #{@default_read_limit}, at most
  #{@max_read_limit}).
  """
  @spec read(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def read(caller_group_id, args) when is_binary(caller_group_id) and is_map(args) do
    with {:ok, loc} <- decode_hit_id(value(args, "hit_id")),
         {:ok, limit} <- validate_limit(args, @default_read_limit, @max_read_limit),
         {:ok, scope} <- CxoTaskSearch.caller_scope(caller_group_id),
         {:ok, target} <- target(scope, loc["g"]),
         {:ok, name} <- target_group_name(scope, target.group_id),
         {:ok, connect} <- target_connect(scope, target.group_id, loc["cn"], loc["p"]),
         {:ok, reader} <- reader(loc["p"]),
         visible_us = visible_us(target),
         {opts, newest_first?} = chat_window(loc["ch"], text(loc["th"]), loc["t"], limit),
         {:ok, page} <-
           reader.search_group_chats(
             %{
               "tenant_id" => scope.tenant_id,
               "apps" => %{text(connect["app_id"]) => visible_us}
             },
             opts
           ),
         rows = List.wrap(page.messages),
         true <- Enum.all?(rows, &(admissible_chat_row?(&1) and &1["chat_id"] == loc["ch"])),
         rows = Enum.filter(rows, &visible?(&1["create_time_us"], visible_us)),
         # Nothing visible to read, or a chat the mirror does not admit as a
         # group chat (it then returns no row): refused alike.
         true <- rows != [] do
      rows = if newest_first?, do: Enum.reverse(rows), else: rows

      messages =
        Enum.map(rows, fn row ->
          %{
            "message_id" => row["message_id"],
            "sender" => non_empty(text(row["actor_label"]), text(row["actor_id"])),
            "text" => row["text"],
            "timestamp" => iso8601_from_us(row["create_time_us"])
          }
        end)

      {:ok,
       %{
         "group_id" => target.group_id,
         "group_name" => name,
         "target_kind" => target.target_kind,
         "source" => loc["p"],
         "chat_id" => loc["ch"],
         "messages" => messages
       }}
    else
      {:error, reason}
      when reason in [
             :cxo_global_read_off,
             :invalid_hit_id,
             :invalid_limit,
             :unauthorized_group,
             :mirror_unavailable
           ] ->
        {:error, reason}

      _ ->
        {:error, :conversation_not_accessible}
    end
  end

  def read(_caller_group_id, _args), do: {:error, :invalid_arguments}

  @doc """
  Whether a mirror row is of a chat this path reads: a group chat by the
  provider's own chat type, or a row that carries none (a message the bot
  sent, a history page), whose chat the mirror query admitted by the types
  of its other rows. Every other chat type, `p2p` first, is refused. This is
  the single place to change when a department bot's private chats are
  opened to the CXO global read.
  """
  @spec admissible_chat_row?(map()) :: boolean()
  def admissible_chat_row?(%{"chat_type" => type, "chat_id" => chat_id})
      when is_binary(type) and is_binary(chat_id) and chat_id != "" do
    String.downcase(String.trim(type)) in ["" | @group_chat_types]
  end

  def admissible_chat_row?(_row), do: false

  # ---------------------------------------------------------------------------
  # Targets and gates
  # ---------------------------------------------------------------------------

  # The tenant's `standard_swarm` targets, in one read.
  defp swarm_targets(scope, group_filter) do
    case CxoReadTargets.list(scope.tenant_id) do
      {:ok, targets} ->
        {:ok,
         Enum.filter(targets, fn target ->
           target.target_kind == @target_kind and
             (is_nil(group_filter) or target.group_id in group_filter) and
             Ids.valid_group_id_for_tenant?(target.group_id, scope.tenant_id)
         end)}

      {:error, _} ->
        {:error, :search_unavailable}
    end
  end

  defp target(scope, group_id) when is_binary(group_id) do
    with true <- Ids.valid_group_id_for_tenant?(group_id, scope.tenant_id),
         {:ok, %{^group_id => %{target_kind: @target_kind} = target}} <-
           CxoReadTargets.get_many(scope.tenant_id, [group_id]) do
      {:ok, target}
    else
      _none -> {:error, :unauthorized_group}
    end
  end

  defp target(_scope, _group_id), do: {:error, :unauthorized_group}

  # The target Group still exists in the tenant and is no `"privacy"` or
  # `"cxo"` Group, whatever the target rows say.
  defp target_group_name(scope, group_id) do
    case GroupDirectory.get_group(group_id, scope.tenant_id) do
      {:ok, %{"group_id" => ^group_id} = group} ->
        if group["project_kind"] in @excluded_project_kinds,
          do: {:error, :conversation_not_accessible},
          else: {:ok, non_empty(text(group["name"]), group_id)}

      _gone ->
        {:error, :conversation_not_accessible}
    end
  end

  defp target_connect(scope, group_id, connect_id, provider)
       when provider in @providers and is_binary(connect_id) do
    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(group_id, connect_id, provider),
         true <- own_app_connect?(connect, scope.tenant_id, group_id) do
      {:ok, connect}
    else
      _ -> {:error, :conversation_not_accessible}
    end
  end

  defp target_connect(_scope, _group_id, _connect_id, _provider),
    do: {:error, :conversation_not_accessible}

  defp own_app_connect?(connect, tenant_id, group_id) do
    connect["provider"] in @providers and is_nil(connect["disabled_at"]) and
      is_nil(connect["deleted_at"]) and connect["tenant_id"] == tenant_id and
      connect["group_id"] == group_id and text(connect["app_id"]) != "" and
      text(connect["connect_id"]) != ""
  end

  # ---------------------------------------------------------------------------
  # Search
  # ---------------------------------------------------------------------------

  defp search_targets(_scope, [], _opts, _limit, _deadline), do: {:ok, []}

  defp search_targets(scope, targets, opts, limit, deadline) do
    owners = app_owners(scope, targets, deadline)

    queries =
      for provider <- @providers,
          apps <- [Map.get(owners, provider, %{})],
          map_size(apps) > 0,
          {:ok, reader} <- [reader(provider)],
          do: {provider, reader, apps}

    case queries do
      [] ->
        {:ok, []}

      queries ->
        results =
          queries
          |> SystemsClock.async_stream(
            fn {provider, reader, apps} ->
              floors = Map.new(apps, fn {app_id, owners} -> {app_id, min_floor(owners)} end)

              case reader.search_group_chats(
                     %{"tenant_id" => scope.tenant_id, "apps" => floors},
                     opts
                   ) do
                {:ok, page} -> {:ok, provider_hits(provider, apps, List.wrap(page.messages))}
                _unavailable -> :error
              end
            end,
            max_concurrency: length(@providers),
            timeout: remaining_ms(deadline),
            on_timeout: :kill_task
          )
          |> Enum.map(fn
            {:ok, {:ok, hits}} -> {:ok, hits}
            _missed -> :error
          end)

        if Enum.all?(results, &(&1 == :error)) do
          {:error, :mirror_unavailable}
        else
          hits =
            results
            |> Enum.flat_map(fn
              {:ok, hits} -> hits
              :error -> []
            end)
            |> Enum.sort_by(&{&1["__sort_us__"], &1["hit_id"]}, :desc)
            |> Enum.take(limit)
            |> Enum.map(&Map.delete(&1, "__sort_us__"))

          {:ok, hits}
        end
    end
  end

  # `%{provider => %{app_id => [owner]}}`: each target's active Feishu and
  # Lark connects, read at most `@connect_concurrency` Groups at a time. An
  # owner is `{group_id, floor_us, name, connect_id}`, in `group_id` order. A
  # Group that cannot be read, is gone, or is a `"privacy"` or `"cxo"` Group
  # gives no owner.
  defp app_owners(scope, targets, deadline) do
    targets
    |> SystemsClock.async_stream(
      fn target ->
        with {:ok, name} <- target_group_name(scope, target.group_id),
             {:ok, connects} <- ProviderConnects.list_group_im_connects(target.group_id) do
          connects
          |> Enum.filter(&own_app_connect?(&1, scope.tenant_id, target.group_id))
          |> Enum.map(fn connect ->
            {connect["provider"], text(connect["app_id"]),
             {target.group_id, visible_us(target), name, text(connect["connect_id"])}}
          end)
        else
          _ -> []
        end
      end,
      max_concurrency: @connect_concurrency,
      timeout: remaining_ms(deadline),
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, entries} -> entries
      {:exit, _reason} -> []
    end)
    |> Enum.group_by(&elem(&1, 0), &Tuple.delete_at(&1, 0))
    |> Map.new(fn {provider, entries} ->
      {provider,
       entries
       |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
       |> Map.new(fn {app_id, owners} -> {app_id, Enum.sort(owners)} end)}
    end)
  end

  defp min_floor(owners), do: owners |> Enum.map(&elem(&1, 1)) |> Enum.min()

  # One hit per message: Feishu/Lark chat and message ids are the same for
  # every app of one provider tenant, so a message read by two target apps is
  # given once, to the lowest `group_id` that admits it.
  defp provider_hits(provider, apps, rows) do
    rows
    |> Enum.flat_map(fn row ->
      ts_us = row["create_time_us"]

      with true <- admissible_chat_row?(row),
           true <- is_integer(ts_us) and ts_us > 0,
           owners when is_list(owners) <- Map.get(apps, row["app_id"]),
           {group_id, _floor, name, connect_id} <-
             Enum.find(owners, fn {_group, floor, _name, _cn} -> ts_us >= floor end) do
        locator =
          %{
            "p" => provider,
            "g" => group_id,
            "cn" => connect_id,
            "ch" => row["chat_id"],
            "t" => ts_us
          }
          |> put_nonblank("th", text(row["thread_id"]))

        [
          {{row["chat_id"], text(row["message_id"])}, group_id,
           %{
             "hit_id" => encode_hit_id(locator),
             "group_id" => group_id,
             "group_name" => name,
             "target_kind" => @target_kind,
             "source" => provider,
             "chat_id" => row["chat_id"],
             "snippet" => truncate_snippet(text(row["text"])),
             "timestamp" => iso8601_from_us(ts_us),
             "__sort_us__" => ts_us
           }}
        ]
      else
        _ -> []
      end
    end)
    |> Enum.sort_by(fn {identity, group_id, _hit} -> {identity, group_id} end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 2))
  end

  # ---------------------------------------------------------------------------
  # Read
  # ---------------------------------------------------------------------------

  # The reader options of a chat read and whether the reader returns them
  # newest first. A thread reads from its start; in a whole chat a hit's time
  # anchors the window on it, with the minute after it.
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

  defp reader("feishu") do
    reader = SystemsRuntime.get_env(:salix_im, :feishu_mirror_reader_mod)

    if FeishuMessageMirror.enabled?() and group_chat_reader?(reader),
      do: {:ok, reader},
      else: {:error, :mirror_unavailable}
  end

  defp reader("lark") do
    reader = LarkMessageRecord.reader()
    if group_chat_reader?(reader), do: {:ok, reader}, else: {:error, :mirror_unavailable}
  end

  defp reader(_provider), do: {:error, :mirror_unavailable}

  defp group_chat_reader?(reader) when is_atom(reader) and not is_nil(reader) do
    Code.ensure_loaded?(reader) and function_exported?(reader, :search_group_chats, 2)
  end

  defp group_chat_reader?(_reader), do: false

  # ---------------------------------------------------------------------------
  # visible_from
  # ---------------------------------------------------------------------------

  defp visible_us(%{visible_from: %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)

  defp visible?(at_us, visible_us) when is_integer(at_us) and at_us > 0, do: at_us >= visible_us
  defp visible?(_at_us, _visible_us), do: false

  # ---------------------------------------------------------------------------
  # Arguments and encoding
  # ---------------------------------------------------------------------------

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
  def encode_hit_id(map) when is_map(map),
    do: @hit_prefix <> Base.url_encode64(Jason.encode!(map), padding: false)

  @doc false
  def decode_hit_id(@hit_prefix <> encoded) do
    with {:ok, raw} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{"p" => provider, "g" => group_id, "cn" => connect_id, "ch" => chat_id} = map}
         when provider in @providers and is_binary(group_id) and is_binary(connect_id) and
                is_binary(chat_id) and chat_id != "" <- Jason.decode(raw),
         true <- is_nil(map["th"]) or is_binary(map["th"]),
         true <- is_nil(map["t"]) or (is_integer(map["t"]) and map["t"] > 0) do
      {:ok, map}
    else
      _ -> {:error, :invalid_hit_id}
    end
  end

  def decode_hit_id(_other), do: {:error, :invalid_hit_id}

  defp remaining_ms(deadline), do: max(deadline - SystemsClock.monotonic_time(:millisecond), 1)

  defp truncate_snippet(str) when byte_size(str) <= 320, do: str
  defp truncate_snippet(str), do: String.slice(str, 0, 240) <> "…"

  defp iso8601_from_us(us) when is_integer(us) and us > 0 do
    case DateTime.from_unix(us, :microsecond) do
      {:ok, dt} -> DateTime.to_iso8601(dt)
      _ -> nil
    end
  end

  defp iso8601_from_us(_us), do: nil

  defp put_nonblank(map, _key, ""), do: map
  defp put_nonblank(map, key, value), do: Map.put(map, key, value)

  defp value(map, key), do: Map.get(map, key, Map.get(map, String.to_atom(key)))

  defp non_empty("", fallback), do: fallback
  defp non_empty(val, _fallback), do: val

  defp text(nil), do: ""
  defp text(val) when is_binary(val), do: String.trim(val)
  defp text(val), do: val |> to_string() |> String.trim()
end
