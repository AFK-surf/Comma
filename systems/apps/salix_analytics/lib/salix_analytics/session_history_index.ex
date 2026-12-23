defmodule SalixAnalytics.SessionHistoryIndex do
  @moduledoc "Cold Session history. Background transfers and foreground searches use isolated HTTP pools."

  require Logger

  @search_finch SalixAgent.SessionHistory.HTTP
  @transfer_finch SalixAgent.SessionHistory.TransferHTTP
  @read_settings [
    {"max_threads", "2"},
    {"do_not_merge_across_partitions_select_final", "1"}
  ]
  @candidate_read_settings [
    {"max_threads", "1"},
    {"max_block_size", "1024"},
    {"allow_prefetched_read_pool_for_remote_filesystem", "0"},
    {"do_not_merge_across_partitions_select_final", "1"}
  ]
  @verify_chunk 16
  @max_verify_rounds 4
  @search_window_seqs 8_192
  @summary_window_seqs 32_768
  @summary_budget_ms 1_500

  def transfer(agent, session, documents) do
    rows =
      Enum.map(documents, fn doc ->
        doc
        |> Map.merge(%{"agent_id" => agent, "session_id" => session})
        |> Map.update!("label", &Jason.encode!/1)
      end)

    body = Enum.map_join(rows, "\n", &Jason.encode!/1)
    sql = "INSERT INTO #{table()} SETTINGS async_insert=0 FORMAT JSONEachRow\n" <> body <> "\n"

    with {:ok, _} <- request(sql, [], [], @transfer_finch),
         {:ok, first} <- fetch(agent, session, hd(documents)["seq"], List.last(documents)["seq"]) do
      if first == documents, do: :ok, else: {:error, :cold_not_visible}
    end
  end

  # terms is nil for a listing; otherwise a row must contain every term. A
  # search reads original records only: summary facts are its episodes.
  def search(agent, session, terms, ceiling, before_seq, before_part, limit) do
    case search_page(agent, session, terms, ceiling, before_seq, before_part, limit, :infinity) do
      {:ok, rows, _resume} -> {:ok, rows}
      error -> error
    end
  end

  def search_page(_agent, _session, _terms, _ceiling, _before_seq, _before_part, limit, _budget)
      when limit <= 0,
      do: {:ok, [], nil}

  def search_page(agent, session, terms, ceiling, before_seq, before_part, limit, budget_ms) do
    terms = terms || []

    predicate =
      if terms == [],
        do: "part=0",
        else:
          [
            "kind<>'fact'"
            | terms
              |> Enum.with_index()
              |> Enum.map(fn {_, i} -> "position(text,{term#{i}:String})>0" end)
          ]
          |> Enum.join(" AND ")

    term_params = bind(terms |> Enum.with_index() |> Enum.map(fn {t, i} -> {"term#{i}", t} end))
    spec = %{extra_prewhere: "", candidate_predicate: predicate, verify_predicate: predicate}

    scan_windows(
      agent,
      session,
      spec,
      term_params,
      start_high(ceiling, before_seq, before_part),
      before_seq,
      before_part,
      limit,
      [],
      @search_window_seqs,
      deadline(budget_ms)
    )
  end

  # Compaction summary rows of one kind that contain any term, newest first.
  def summaries(_agent, _session, _kind, terms, _ceiling, limit)
      when terms == [] or limit <= 0,
      do: {:ok, []}

  def summaries(agent, session, kind, terms, ceiling, limit) do
    term_predicate =
      terms
      |> Enum.with_index()
      |> Enum.map_join(" OR ", fn {_, i} -> "position(text,{term#{i}:String})>0" end)

    spec = %{
      extra_prewhere: " AND tool_name={kind:String}",
      candidate_predicate: term_predicate,
      verify_predicate: "tool_name={kind:String} AND (#{term_predicate})"
    }

    extra_params =
      bind(kind: kind) ++
        bind(terms |> Enum.with_index() |> Enum.map(fn {t, i} -> {"term#{i}", t} end))

    case scan_windows(
           agent,
           session,
           spec,
           extra_params,
           ceiling,
           ceiling + 1,
           0,
           limit,
           [],
           @summary_window_seqs,
           deadline(@summary_budget_ms)
         ) do
      {:ok, rows, _resume} -> {:ok, rows}
      error -> error
    end
  end

  defp fetch(agent, session, first, last) do
    read_rows(
      """
      SELECT seq,part,text,kind,tool_name,label FROM #{table()} FINAL
      PREWHERE agent_id={agent:String} AND session_id={session:String}
        AND seq>={first:UInt64} AND seq<={last:UInt64}
      ORDER BY seq,part LIMIT 129 FORMAT JSONEachRow
      """,
      params(agent, session) ++ bind(first: first, last: last),
      @transfer_finch
    )
  end

  defp start_high(ceiling, before_seq, before_part) do
    before_high = if before_part > 0, do: before_seq, else: before_seq - 1
    min(ceiling, before_high)
  end

  defp deadline(:infinity), do: :infinity

  defp deadline(budget_ms) when is_integer(budget_ms) and budget_ms >= 0,
    do: SystemsClock.monotonic_time(:millisecond) + budget_ms

  # Multi-tenant partitions can overlap across many unmerged parts, so running
  # FINAL directly over the whole session forces ReplacingSorted to buffer a
  # full text granule per part simultaneously. Each query bounds itself to a
  # newest-first seq window with single-threaded small blocks and remote
  # prefetch disabled; stage 1 scans candidate primary keys without FINAL and
  # stage 2 verifies only those keys under FINAL with primary-key PREWHERE so
  # non-matching parts never read `text`.
  defp scan_windows(
         _agent,
         _session,
         _spec,
         _extra_params,
         high,
         _before_seq,
         _before_part,
         limit,
         acc,
         _window_seqs,
         _deadline
       )
       when high <= 0 or length(acc) >= limit,
       do: {:ok, Enum.take(acc, limit), nil}

  defp scan_windows(
         agent,
         session,
         spec,
         extra_params,
         high,
         before_seq,
         before_part,
         limit,
         acc,
         window_seqs,
         deadline
       ) do
    low = max(high - window_seqs, 0)

    with {:ok, acc} <-
           paged_read(
             agent,
             session,
             spec,
             extra_params,
             low,
             high,
             before_seq,
             before_part,
             limit,
             acc,
             @max_verify_rounds
           ) do
      cond do
        length(acc) >= limit or low == 0 ->
          {:ok, Enum.take(acc, limit), nil}

        deadline != :infinity and SystemsClock.monotonic_time(:millisecond) >= deadline ->
          {:ok, acc, {low + 1, 0}}

        true ->
          scan_windows(
            agent,
            session,
            spec,
            extra_params,
            low,
            low + 1,
            0,
            limit,
            acc,
            window_seqs,
            deadline
          )
      end
    end
  end

  defp paged_read(
         _agent,
         _session,
         _spec,
         _extra_params,
         _low,
         _ceiling,
         _before_seq,
         _before_part,
         _limit,
         _acc,
         0
       ) do
    Logger.warning("session history clickhouse backfill limit reached")
    {:error, :cold_unavailable}
  end

  defp paged_read(
         agent,
         session,
         spec,
         extra_params,
         low,
         ceiling,
         before_seq,
         before_part,
         limit,
         acc,
         rounds_left
       ) do
    need = limit - length(acc)

    with {:ok, candidates} <-
           candidate_keys(
             agent,
             session,
             spec,
             extra_params,
             low,
             ceiling,
             before_seq,
             before_part,
             need
           ) do
      case candidates do
        [] ->
          {:ok, acc}

        _ ->
          with {:ok, verified} <-
                 verify_candidates(
                   agent,
                   session,
                   spec.verify_predicate,
                   extra_params,
                   candidates
                 ) do
            acc = acc ++ verified

            if length(acc) >= limit or length(candidates) < need do
              {:ok, Enum.take(acc, limit)}
            else
              {next_before_seq, next_before_part} = List.last(candidates)

              paged_read(
                agent,
                session,
                spec,
                extra_params,
                low,
                ceiling,
                next_before_seq,
                next_before_part,
                limit,
                acc,
                rounds_left - 1
              )
            end
          end
      end
    end
  end

  defp candidate_keys(
         agent,
         session,
         spec,
         extra_params,
         low,
         ceiling,
         before_seq,
         before_part,
         limit
       ) do
    sql = """
    SELECT seq,part FROM #{table()}
    PREWHERE agent_id={agent:String} AND session_id={session:String}
      AND seq>{low:UInt64} AND seq<={ceiling:UInt64}
      AND (seq,part)<({before:UInt64},{part:UInt32})#{spec.extra_prewhere}
    WHERE #{spec.candidate_predicate}
    GROUP BY seq,part
    ORDER BY seq DESC,part DESC LIMIT {limit:UInt32} FORMAT JSONEachRow
    """

    query_params =
      params(agent, session) ++
        bind(low: low, ceiling: ceiling, before: before_seq, part: before_part, limit: limit) ++
        extra_params

    with {:ok, body} <- request(sql, query_params, @candidate_read_settings, @search_finch) do
      keys =
        body
        |> String.split("\n", trim: true)
        |> Enum.map(fn line ->
          %{"seq" => seq, "part" => part} = Jason.decode!(line)
          true = is_integer(seq) and seq >= 0 and is_integer(part) and part >= 0
          {seq, part}
        end)

      {:ok, keys}
    end
  end

  defp verify_candidates(agent, session, predicate, extra_params, candidates) do
    candidates
    |> Enum.chunk_every(@verify_chunk)
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, acc} ->
      seqs =
        chunk
        |> Enum.map(&elem(&1, 0))
        |> Enum.uniq()
        |> Enum.map_join(",", &Integer.to_string/1)

      tuples =
        Enum.map_join(chunk, ",", fn {seq, part} ->
          "(#{Integer.to_string(seq)},#{Integer.to_string(part)})"
        end)

      sql = """
      SELECT seq,part,text,kind,tool_name,label FROM #{table()} FINAL
      PREWHERE agent_id={agent:String} AND session_id={session:String}
        AND seq IN (#{seqs}) AND (seq,part) IN (#{tuples})
      WHERE #{predicate}
      ORDER BY seq DESC,part DESC LIMIT {limit:UInt32} FORMAT JSONEachRow
      """

      query_params = params(agent, session) ++ bind(limit: length(chunk)) ++ extra_params

      case read_rows(sql, query_params, @search_finch, @candidate_read_settings) do
        {:ok, rows} -> {:cont, {:ok, acc ++ rows}}
        error -> {:halt, error}
      end
    end)
  end

  defp read_rows(sql, params, finch, settings \\ @read_settings) do
    with {:ok, body} <- request(sql, params, settings, finch) do
      rows = body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      {:ok, Enum.map(rows, &Map.update!(&1, "label", fn label -> Jason.decode!(label) end))}
    end
  end

  defp params(agent, session), do: bind(agent: agent, session: session)

  defp database(cfg),
    do: cfg[:database] || (cfg[:table] || "salix_analytics.events") |> String.split(".") |> hd()

  defp table do
    cfg = SystemsRuntime.get_env(:salix_analytics, :clickhouse, [])
    database(cfg) <> ".agent_session_history"
  end

  defp bind(values),
    do: Enum.map(values, fn {key, value} -> {"param_#{key}", escape_parameter(value)} end)

  defp escape_parameter(value) do
    value
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("\n", "\\n")
    |> String.replace("\r", "\\r")
    |> String.replace("\t", "\\t")
    |> String.replace(<<0>>, "\\0")
  end

  defp request(sql, params, extra_settings, finch) do
    cfg = SystemsRuntime.get_env(:salix_analytics, :clickhouse, [])

    database = database(cfg)

    if is_binary(cfg[:base_url]) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, database) do
      headers = [
        {"x-clickhouse-user", cfg[:user] || "default"},
        {"x-clickhouse-key", cfg[:password] || ""}
      ]

      settings =
        [
          {"max_execution_time", "2"},
          {"max_rows_to_read", "2097152"},
          {"max_bytes_to_read", "268435456"},
          {"max_memory_usage", "268435456"},
          {"output_format_json_quote_64bit_integers", "0"}
        ] ++ extra_settings

      case Req.post(cfg[:base_url],
             body: sql,
             headers: headers,
             params: settings ++ params,
             retry: false,
             redirect: false,
             decode_body: false,
             finch: finch,
             receive_timeout: 3_000,
             pool_timeout: 1_000,
             into: fn {:data, chunk}, {req, resp} ->
               body = (resp.body || "") <> chunk

               if byte_size(body) > 8 * 1024 * 1024,
                 do: {:halt, {req, %{resp | body: "", status: 413}}},
                 else: {:cont, {req, %{resp | body: body}}}
             end
           ) do
        {:ok, %{status: 200, body: body}} when is_binary(body) ->
          {:ok, body}

        {:ok, %{status: status} = resp} ->
          Logger.warning(
            "session history clickhouse request failed status=#{status} code=#{exception_code(Map.get(resp, :headers))} body_bytes=#{body_bytes(Map.get(resp, :body))}"
          )

          {:error, :cold_unavailable}

        {:error, reason} ->
          Logger.warning(
            "session history clickhouse transport error reason=#{safe_error_reason(reason)}"
          )

          {:error, :cold_unavailable}
      end
    else
      if is_binary(cfg[:base_url]) and cfg[:base_url] != "" do
        Logger.warning("session history clickhouse unavailable reason=invalid_database")
      end

      {:error, :cold_unavailable}
    end
  rescue
    exception ->
      Logger.warning(
        "session history clickhouse raised exception=#{inspect(exception.__struct__)}"
      )

      {:error, :cold_unavailable}
  catch
    kind, _reason ->
      Logger.warning("session history clickhouse caught kind=#{inspect(kind)}")
      {:error, :cold_unavailable}
  end

  defp exception_code(headers) when is_map(headers) do
    headers
    |> Enum.find_value("none", fn {key, value} ->
      if String.downcase(to_string(key)) == "x-clickhouse-exception-code",
        do: normalize_exception_code(value)
    end)
  end

  defp exception_code(headers) when is_list(headers) do
    headers
    |> Enum.find_value("none", fn
      {key, value} ->
        if String.downcase(to_string(key)) == "x-clickhouse-exception-code",
          do: normalize_exception_code(value)

      _ ->
        nil
    end)
  end

  defp exception_code(_headers), do: "none"

  defp normalize_exception_code([first | _]), do: normalize_exception_code(first)

  defp normalize_exception_code(value) when is_binary(value) do
    trimmed = String.trim(value)
    if Regex.match?(~r/\A\d{1,6}\z/, trimmed), do: trimmed, else: "none"
  end

  defp normalize_exception_code(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_exception_code(_value), do: "none"

  defp body_bytes(body) when is_binary(body), do: byte_size(body)
  defp body_bytes(_body), do: 0

  defp safe_error_reason(%{__struct__: mod, reason: reason}) when is_atom(reason),
    do: "#{inspect(mod)}:#{reason}"

  defp safe_error_reason(%{__struct__: mod}), do: inspect(mod)
  defp safe_error_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_error_reason(_reason), do: "unknown"
end
