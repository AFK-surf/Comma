defmodule SalixIM.Provider.Slack.MessageSearch do
  @moduledoc """
  Group-owned, cross-channel search over retained Slack messages and media.

  The caller scope comes only from GroupDirectory. Connect/channel/workspace
  input narrows that scope; no query authorizes through personal Slack identity
  or per-channel/file provider requests. Current connect owners are checked
  after canonical source and PG publication observations. Background Loop calls
  additionally enforce
  `SalixIM.Provider.Slack.MessageRead.loop_channel_member_status/2`: `D*` 1:1 DMs
  are stripped with zero I/O before persisting pagination windows, while remaining
  non-DM candidates are stored only as content-free keys in opaque windows and
  lazily verified per page before fetching `excerpts`, failing unavailable on
  transient Slack errors without overwriting the pagination window.
  See `docs/storage-search.md`.
  """
  alias SalixIM.{GroupDirectory, ProviderConnects}
  alias SalixIM.Provider.Slack.MessageRead
  alias SalixIM.SlackMessageMirror.Row
  alias SalixStore.{SlackSearchCatalog, SlackSearchSources, SlackSearchWindows}

  @kinds ~w(message_text image video_segment ocr_text asr_transcript document_text)
  @unavailable "Message search is unavailable; retry later or read channel/thread history."
  @loop_max_channel_checks 10

  def search(scope, connect_id, params, default_mode \\ "hybrid") do
    # One budget covers ranking, source/publication/owner observations and the
    # page write. OTP owns worker cancellation; no per-channel timeout loop.
    context = SystemsObservability.Context.capture()
    tool_context = SalixIM.Provider.current_tool_context()

    task =
      SystemsRuntime.Task.async(fn ->
        SystemsObservability.Context.run(context, fn ->
          loop? = MessageRead.loop_context?(tool_context)
          do_search(scope, connect_id, params, default_mode, loop?)
        end)
      end)

    case SystemsClock.yield(task, 10_000) || SystemsRuntime.Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, "Message search timed out; narrow the search or retry later."}
    end
  end

  defp do_search(scope, connect_id, params, default_mode, loop?) do
    reader = SystemsRuntime.get_env(:salix_im, :slack_message_search_reader)

    with true <- is_atom(reader) and not is_nil(reader) and reader.active?(),
         {:ok, request, candidates, expires_at, loop_cache} <-
           window(scope, connect_id, params, default_mode, reader, loop?),
         {:ok, visible} <- visible(scope, candidates, reader, loop?),
         {:ok, page, remaining} <- split_page(scope, visible, request["count"], loop?, loop_cache),
         {:ok, excerpts} <- reader.excerpts(scope, page),
         {:ok, cursor} <- SlackSearchWindows.put(scope, request, remaining, expires_at) do
      positions =
        Map.new(page |> Enum.with_index(), fn {row, n} -> {{row["build_id"], row["unit"]}, n} end)

      messages =
        excerpts
        |> Enum.sort_by(&Map.fetch!(positions, {&1["build_id"], &1["unit"]}))
        |> Enum.map(&Map.drop(&1, ["build_id", "unit"]))

      {:ok,
       %{
         "messages" => messages,
         "next_cursor" => cursor,
         "coverage" => %{
           "kind" => "messages_and_attachments",
           "best_effort" => true,
           "oldest" => timestamp(request["oldest"]),
           "latest" => timestamp(request["latest"]),
           "description" =>
             "Partial background index of retained messages in this group's connected data domains. " <>
               "Includes completed text slices, images, video segments, OCR, speech transcripts and documents. " <>
               "Pending, failed, unsupported or oversized content may be missing; no matches does not prove absence. " <>
               "File extraction is a background snapshot. Pagination uses a finite result window and rechecks current access."
         }
       }}
    else
      {:error, :semantic_busy} ->
        failure("search_busy", "Message search is busy; retry shortly.")

      {:error, :read_over_budget} ->
        {:error,
         "Message search exceeded its read budget; narrow the time, workspace, channel or connect."}

      {:error, :search_scope_over_budget} ->
        {:error, "Message search covers at most 64 connects per request; select a connect."}

      {:error, :loop_search_scope_over_budget} ->
        {:error,
         "Background Loop message search with an explicit channel covers at most #{@loop_max_channel_checks} connects per request; select a connect or workspace."}

      {:error, :search_window_expired} ->
        {:error,
         "This search window expired or is unavailable in this group; start a new search."}

      {:error, :invalid_search_cursor} ->
        {:error,
         "Invalid cursor; pass the exact next_cursor returned by the previous page, or omit cursor and start a new search with query."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      _ ->
        {:error, @unavailable}
    end
  rescue
    _ -> {:error, @unavailable}
  catch
    _, _ -> {:error, @unavailable}
  end

  defp failure(error_class, summary),
    do:
      {:error, %{"error_class" => error_class, "message" => summary, "public_summary" => summary}}

  defp window(scope, connect_id, %{"cursor" => token} = params, _mode, _reader, loop?) do
    with {:params, true} <- {:params, Map.keys(params) == ["cursor"]},
         {:ok, request, candidates, expires_at} <- SlackSearchWindows.get(scope, token),
         :ok <- validate_window_request(request),
         {:params, true} <- {:params, connect_id in ["", request["connect_id"]]},
         :ok <- reject_loop_dm_channel(loop?, request["channel"]),
         {:ok, loop_cache} <- loop_cursor_channel_gate(loop?, scope, request) do
      {:ok, request, candidates, expires_at, loop_cache}
    else
      {:params, false} ->
        {:error, "Continue with cursor alone and the original optional connect_id."}

      error ->
        error
    end
  end

  defp window(scope, connect_id, params, default_mode, reader, loop?) do
    with {:ok, request} <- arguments(params, connect_id, default_mode),
         :ok <- reject_loop_dm_channel(loop?, request["channel"]),
         {:ok, connects} <-
           SlackSearchCatalog.connects(scope.tenant_id, scope.group_id, connect_id),
         {:ok, loop_cache} <- loop_explicit_channel_gate(loop?, scope, connects, request),
         {:ok, candidates} <- reader.candidates(scope, connects, request) do
      {:ok, request, candidates, nil, loop_cache}
    end
  end

  defp validate_window_request(request) when is_map(request) do
    if request["kind"] in [nil, "" | @kinds] and
         is_binary(request["connect_id"]) and
         is_binary(request["channel"]) and
         is_binary(request["workspace"]) and
         is_integer(request["count"]) and request["count"] in 1..20 do
      :ok
    else
      {:error, :invalid_search_cursor}
    end
  end

  defp validate_window_request(_request), do: {:error, :invalid_search_cursor}

  defp visible(_scope, [], _reader, _loop?), do: {:ok, []}

  defp visible(scope, candidates, reader, loop?) do
    with {:ok, current} <- reader.current_sources(scope.tenant_id, candidates),
         source_valid = Enum.filter(candidates, &current_source?(&1, current)),
         {:ok, published} <- SlackSearchSources.visible(source_valid),
         published_valid = Enum.filter(source_valid, &MapSet.member?(published, &1["build_id"])),
         {:ok, current_scope} <- GroupDirectory.scope_for_agent(scope.agent_id),
         true <-
           current_scope.tenant_id == scope.tenant_id and current_scope.group_id == scope.group_id,
         {:ok, allowed} <- ProviderConnects.authorize_message_search(scope, published_valid),
         {:ok, known} <- SlackSearchCatalog.known_candidates(published_valid) do
      authorized =
        Enum.filter(
          published_valid,
          &(MapSet.member?(allowed, {&1["connect_id"], &1["workspace_id"]}) and
              MapSet.member?(known, &1["build_id"]))
        )

      {:ok, strip_loop_disallowed_without_io(authorized, loop?)}
    else
      false -> {:error, :search_scope_changed}
      error -> error
    end
  end

  defp reject_loop_dm_channel(true, channel) when is_binary(channel) do
    if String.starts_with?(channel, ["D", "d"]),
      do: {:error, MessageRead.loop_channel_error()},
      else: :ok
  end

  defp reject_loop_dm_channel(_loop?, _channel), do: :ok

  defp loop_cursor_channel_gate(false, _scope, _request), do: {:ok, %{}}
  defp loop_cursor_channel_gate(true, _scope, %{"channel" => ""}), do: {:ok, %{}}

  defp loop_cursor_channel_gate(true, scope, request) do
    with {:ok, connects} <-
           SlackSearchCatalog.connects(scope.tenant_id, scope.group_id, request["connect_id"]) do
      loop_explicit_channel_gate(true, scope, connects, request)
    end
  end

  defp loop_explicit_channel_gate(false, _scope, _connects, _request), do: {:ok, %{}}
  defp loop_explicit_channel_gate(true, _scope, _connects, %{"channel" => ""}), do: {:ok, %{}}

  defp loop_explicit_channel_gate(true, scope, connects, %{
         "channel" => channel,
         "workspace" => workspace
       }) do
    matching_connects =
      if workspace == "",
        do: connects,
        else: Enum.filter(connects, &(&1["workspace_id"] == workspace))

    if length(matching_connects) > @loop_max_channel_checks do
      {:error, :loop_search_scope_over_budget}
    else
      case Enum.reduce_while(matching_connects, {:ok, false, %{}}, fn row,
                                                                      {:ok, any_ok?, cache} ->
             cid = row["connect_id"]

             case load_loop_connect(scope, cid, row["workspace_id"]) do
               {:ok, connect} ->
                 case MessageRead.loop_channel_member_status(connect, channel) do
                   :ok ->
                     {:cont, {:ok, true, Map.put(cache, {cid, channel}, true)}}

                   :denied ->
                     {:cont, {:ok, any_ok?, Map.put(cache, {cid, channel}, false)}}

                   {:error, :transient} ->
                     {:halt, {:error, :search_unavailable}}
                 end

               :error ->
                 {:cont, {:ok, any_ok?, Map.put(cache, {cid, channel}, false)}}
             end
           end) do
        {:error, :search_unavailable} -> {:error, :search_unavailable}
        {:ok, true, cache} -> {:ok, cache}
        {:ok, false, _cache} -> {:error, MessageRead.loop_channel_error()}
      end
    end
  end

  defp strip_loop_disallowed_without_io(candidates, false), do: candidates

  defp strip_loop_disallowed_without_io(candidates, true) do
    Enum.filter(candidates, fn cand ->
      cid = cand["connect_id"]
      channel_id = cand["channel_id"]

      is_binary(cid) and cid != "" and is_binary(channel_id) and channel_id != "" and
        not String.starts_with?(channel_id, ["D", "d"])
    end)
  end

  defp split_page(_scope, visible, count, false, _loop_cache) do
    {page, remaining} = Enum.split(visible, count)
    {:ok, page, remaining}
  end

  defp split_page(scope, visible, count, true, loop_cache) do
    take_loop_page(scope, visible, count, [], %{}, loop_cache, 0)
  end

  defp take_loop_page(_scope, [], _need, page_rev, _connect_cache, _channel_cache, _new_checks),
    do: {:ok, Enum.reverse(page_rev), []}

  defp take_loop_page(
         _scope,
         remaining,
         0,
         page_rev,
         _connect_cache,
         channel_cache,
         _new_checks
       ) do
    {:ok, Enum.reverse(page_rev), drop_known_denied_candidates(remaining, channel_cache)}
  end

  defp take_loop_page(
         scope,
         [cand | rest] = remaining,
         need,
         page_rev,
         connect_cache,
         channel_cache,
         new_checks
       ) do
    cid = cand["connect_id"]
    channel_id = cand["channel_id"]
    key = {cid, channel_id}

    case Map.fetch(channel_cache, key) do
      {:ok, true} ->
        take_loop_page(
          scope,
          rest,
          need - 1,
          [cand | page_rev],
          connect_cache,
          channel_cache,
          new_checks
        )

      {:ok, false} ->
        take_loop_page(scope, rest, need, page_rev, connect_cache, channel_cache, new_checks)

      :error when new_checks >= @loop_max_channel_checks ->
        {:ok, Enum.reverse(page_rev), drop_known_denied_candidates(remaining, channel_cache)}

      :error ->
        {connect_result, connect_cache} =
          case Map.fetch(connect_cache, {cid, cand["workspace_id"]}) do
            {:ok, cached} ->
              {cached, connect_cache}

            :error ->
              loaded = load_loop_connect(scope, cid, cand["workspace_id"])
              {loaded, Map.put(connect_cache, {cid, cand["workspace_id"]}, loaded)}
          end

        status =
          case connect_result do
            {:ok, connect} -> MessageRead.loop_channel_member_status(connect, channel_id)
            :error -> :denied
          end

        case status do
          :ok ->
            take_loop_page(
              scope,
              rest,
              need - 1,
              [cand | page_rev],
              connect_cache,
              Map.put(channel_cache, key, true),
              new_checks + 1
            )

          :denied ->
            take_loop_page(
              scope,
              rest,
              need,
              page_rev,
              connect_cache,
              Map.put(channel_cache, key, false),
              new_checks + 1
            )

          {:error, :transient} ->
            {:error, :search_unavailable}
        end
    end
  end

  defp drop_known_denied_candidates(candidates, channel_cache) do
    Enum.reject(candidates, fn cand ->
      Map.get(channel_cache, {cand["connect_id"], cand["channel_id"]}) == false
    end)
  end

  defp load_loop_connect(scope, connect_id, workspace_id)
       when is_binary(connect_id) and connect_id != "" and is_binary(workspace_id) and
              workspace_id != "" do
    case ProviderConnects.get_active_connect_by_id(scope.group_id, connect_id, "slack") do
      {:ok, connect} ->
        if connect["tenant_id"] == scope.tenant_id and connect["group_id"] == scope.group_id and
             connect["workspace_id"] == workspace_id,
           do: {:ok, connect},
           else: :error

      _other ->
        :error
    end
  end

  defp load_loop_connect(_scope, _connect_id, _workspace_id), do: :error

  defp current_source?(candidate, current) do
    key = {candidate["workspace_id"], candidate["channel_id"], candidate["message_ts_us"]}

    case current[key] do
      %{deleted: false, message_identity: m, payload_identity: p} ->
        m == candidate["message_identity"] and p == candidate["payload_identity"]

      _ ->
        false
    end
  end

  @search_params ~w(query mode count limit channel workspace sender kind oldest latest)

  defp arguments(params, connect_id, default_mode) when is_map(params) do
    with :ok <- reject_unknown_params(params),
         {:ok, count} <- search_count(params) do
      query = Map.get(params, "query")
      mode = Map.get(params, "mode", default_mode)
      channel = Map.get(params, "channel", "")
      workspace = Map.get(params, "workspace", "")
      sender = Map.get(params, "sender", "")
      kind = Map.get(params, "kind", "")

      with true <- is_binary(query) and byte_size(query) in 1..4096 and String.trim(query) != "",
           true <- mode in ~w(keyword semantic hybrid),
           true <-
             is_binary(channel) and
               (channel == "" or Regex.match?(~r/\A[CGD][A-Za-z0-9]{1,64}\z/, channel)),
           true <- is_binary(workspace) and byte_size(workspace) <= 128,
           true <- is_binary(sender) and byte_size(sender) <= 128,
           true <- kind == "" or kind in @kinds,
           {:ok, oldest} <- optional_bound(params, "oldest", 0),
           {:ok, latest} <-
             optional_bound(params, "latest", SystemsClock.system_time(:microsecond)),
           true <- oldest >= 0 and oldest < latest do
        {:ok,
         %{
           "query" => query,
           "mode" => mode,
           "count" => count,
           "connect_id" => connect_id,
           "channel" => channel,
           "workspace" => workspace,
           "sender" => sender,
           "kind" => kind,
           "oldest" => oldest,
           "latest" => latest
         }}
      else
        _ ->
          {:error,
           "Require query (1–4096 UTF-8 bytes); mode keyword/semantic/hybrid; count (or limit) 1–20. " <>
             "Channel, workspace, sender, kind and oldest/latest Slack timestamps are optional narrowing filters."}
      end
    end
  end

  defp arguments(_, _, _), do: {:error, "Message search parameters must be an object."}

  defp reject_unknown_params(params) do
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
         "unknown parameter(s): #{Enum.join(extra, ", ")}; supported: query, mode, count (or limit), channel, workspace, sender, kind, oldest, latest, cursor"}
  end

  defp search_count(params) do
    has_count = Map.has_key?(params, "count")
    has_limit = Map.has_key?(params, "limit")

    case {has_count, has_limit} do
      {false, false} ->
        {:ok, 10}

      {true, false} ->
        validate_count(params["count"], "count")

      {false, true} ->
        validate_count(params["limit"], "limit")

      {true, true} ->
        with {:ok, count} <- validate_count(params["count"], "count"),
             {:ok, limit} <- validate_count(params["limit"], "limit") do
          if count == limit,
            do: {:ok, count},
            else: {:error, "pass either count or limit, not conflicting values"}
        end
    end
  end

  defp validate_count(value, _field) when is_integer(value) and value in 1..20, do: {:ok, value}

  defp validate_count(_value, field),
    do: {:error, "#{field} must be an integer between 1 and 20"}

  defp optional_bound(params, key, default) do
    if Map.has_key?(params, key) do
      bound(params[key])
    else
      {:ok, default}
    end
  end

  defp bound(value) when is_binary(value), do: Row.slack_ts_micros(value)
  defp bound(_), do: :error

  defp timestamp(us),
    do:
      "#{div(us, 1_000_000)}.#{us |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")}"
end
