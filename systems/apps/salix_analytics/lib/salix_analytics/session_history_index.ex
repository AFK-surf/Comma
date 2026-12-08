defmodule SalixAnalytics.SessionHistoryIndex do
  @moduledoc "Cold Session history. Background transfers and foreground searches use isolated HTTP pools."

  require Logger

  @search_finch SalixAgent.SessionHistory.HTTP
  @transfer_finch SalixAgent.SessionHistory.TransferHTTP
  @read_settings [
    {"max_threads", "2"},
    {"do_not_merge_across_partitions_select_final", "1"}
  ]
  @verify_chunk 16
  @max_verify_rounds 4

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
  def search(_agent, _session, _terms, _ceiling, _before_seq, _before_part, limit)
      when limit <= 0,
      do: {:ok, []}

  def search(agent, session, terms, ceiling, before_seq, before_part, limit) do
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

    paged_read(
      agent,
      session,
      predicate,
      term_params,
      ceiling,
      before_seq,
      before_part,
      limit,
      [],
      @max_verify_rounds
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

    predicate = "tool_name={kind:String} AND (#{term_predicate})"

    extra_params =
      bind(kind: kind) ++
        bind(terms |> Enum.with_index() |> Enum.map(fn {t, i} -> {"term#{i}", t} end))

    paged_read(
      agent,
      session,
      predicate,
      extra_params,
      ceiling,
      ceiling + 1,
      0,
      limit,
      [],
      @max_verify_rounds
    )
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

  # Multi-tenant partitions can overlap across many unmerged parts, so running
  # FINAL directly over the whole session forces ReplacingSorted to buffer a
  # full text granule per part simultaneously. Stage 1 scans candidate primary
  # keys without FINAL (streaming with bounded threads); stage 2 verifies only
  # those keys under FINAL with primary-key PREWHERE so non-matching parts never
  # read `text`.
  defp paged_read(
         _agent,
         _session,
         _predicate,
         _extra_params,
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
         predicate,
         extra_params,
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
             predicate,
             extra_params,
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
                 verify_candidates(agent, session, predicate, extra_params, candidates) do
            acc = acc ++ verified

            if length(acc) >= limit or length(candidates) < need do
              {:ok, Enum.take(acc, limit)}
            else
              {next_before_seq, next_before_part} = List.last(candidates)

              paged_read(
                agent,
                session,
                predicate,
                extra_params,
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
         predicate,
         extra_params,
         ceiling,
         before_seq,
         before_part,
         limit
       ) do
    sql = """
    SELECT seq,part FROM #{table()}
    PREWHERE agent_id={agent:String} AND session_id={session:String}
      AND seq<={ceiling:UInt64} AND (seq,part)<({before:UInt64},{part:UInt32})
    WHERE #{predicate}
    GROUP BY seq,part
    ORDER BY seq DESC,part DESC LIMIT {limit:UInt32} FORMAT JSONEachRow
    """

    query_params =
      params(agent, session) ++
        bind(ceiling: ceiling, before: before_seq, part: before_part, limit: limit) ++
        extra_params

    with {:ok, body} <- request(sql, query_params, @read_settings, @search_finch) do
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

      case read_rows(sql, query_params, @search_finch) do
        {:ok, rows} -> {:cont, {:ok, acc ++ rows}}
        error -> {:halt, error}
      end
    end)
  end

  defp read_rows(sql, params, finch) do
    with {:ok, body} <- request(sql, params, @read_settings, finch) do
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
