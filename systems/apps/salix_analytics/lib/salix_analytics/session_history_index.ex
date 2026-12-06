defmodule SalixAnalytics.SessionHistoryIndex do
  @moduledoc "Cold Session history. Inserts and confirmation use the same bounded HTTP read route."

  require Logger

  def transfer(agent, session, documents) do
    rows =
      Enum.map(documents, fn doc ->
        doc
        |> Map.merge(%{"agent_id" => agent, "session_id" => session})
        |> Map.update!("label", &Jason.encode!/1)
      end)

    body = Enum.map_join(rows, "\n", &Jason.encode!/1)
    sql = "INSERT INTO #{table()} SETTINGS async_insert=0 FORMAT JSONEachRow\n" <> body <> "\n"

    with {:ok, _} <- request(sql, []),
         {:ok, first} <- fetch(agent, session, hd(documents)["seq"], List.last(documents)["seq"]) do
      if first == documents, do: :ok, else: {:error, :cold_not_visible}
    end
  end

  # terms is nil for a listing; otherwise a row must contain every term. A
  # search reads original records only: summary facts are its episodes.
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

    sql = """
    SELECT seq,part,text,kind,tool_name,label FROM #{table()} FINAL
    PREWHERE agent_id={agent:String} AND session_id={session:String}
    WHERE seq<={ceiling:UInt64} AND (seq,part)<({before:UInt64},{part:UInt32})
      AND #{predicate}
    ORDER BY seq DESC,part DESC LIMIT {limit:UInt32} FORMAT JSONEachRow
    """

    read(
      sql,
      params(agent, session) ++
        bind(
          ceiling: ceiling,
          before: before_seq,
          part: before_part,
          limit: limit
        ) ++
        bind(terms |> Enum.with_index() |> Enum.map(fn {t, i} -> {"term#{i}", t} end))
    )
  end

  # Compaction summary rows of one kind that contain any term, newest first.
  def summaries(agent, session, kind, terms, ceiling, limit) do
    predicate =
      terms
      |> Enum.with_index()
      |> Enum.map_join(" OR ", fn {_, i} -> "position(text,{term#{i}:String})>0" end)

    sql = """
    SELECT seq,part,text,kind,tool_name,label FROM #{table()} FINAL
    PREWHERE agent_id={agent:String} AND session_id={session:String}
    WHERE seq<={ceiling:UInt64} AND tool_name={kind:String} AND (#{predicate})
    ORDER BY seq DESC,part DESC LIMIT {limit:UInt32} FORMAT JSONEachRow
    """

    read(
      sql,
      params(agent, session) ++
        bind(ceiling: ceiling, kind: kind, limit: limit) ++
        bind(terms |> Enum.with_index() |> Enum.map(fn {t, i} -> {"term#{i}", t} end))
    )
  end

  defp fetch(agent, session, first, last) do
    read(
      """
      SELECT seq,part,text,kind,tool_name,label FROM #{table()} FINAL
      PREWHERE agent_id={agent:String} AND session_id={session:String}
      WHERE seq>={first:UInt64} AND seq<={last:UInt64}
      ORDER BY seq,part LIMIT 129 FORMAT JSONEachRow
      """,
      params(agent, session) ++ bind(first: first, last: last)
    )
  end

  defp read(sql, params) do
    with {:ok, body} <- request(sql, params) do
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

  defp request(sql, params) do
    cfg = SystemsRuntime.get_env(:salix_analytics, :clickhouse, [])

    database = database(cfg)

    if is_binary(cfg[:base_url]) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, database) do
      headers = [
        {"x-clickhouse-user", cfg[:user] || "default"},
        {"x-clickhouse-key", cfg[:password] || ""}
      ]

      settings = [
        {"max_execution_time", "2"},
        {"max_rows_to_read", "2097152"},
        {"max_bytes_to_read", "268435456"},
        {"max_memory_usage", "268435456"},
        {"output_format_json_quote_64bit_integers", "0"}
      ]

      case Req.post(cfg[:base_url],
             body: sql,
             headers: headers,
             params: settings ++ params,
             retry: false,
             redirect: false,
             finch: SalixAgent.SessionHistory.HTTP,
             receive_timeout: 3_000,
             pool_timeout: 100,
             into: fn {:data, chunk}, {req, resp} ->
               body = (resp.body || "") <> chunk

               if byte_size(body) > 8 * 1024 * 1024,
                 do: {:halt, {req, %{resp | body: "", status: 413}}},
                 else: {:cont, {req, %{resp | body: body}}}
             end
           ) do
        {:ok, %{status: 200, body: body}} when is_binary(body) ->
          {:ok, body}

        {:ok, %{status: 200}} ->
          Logger.warning("session history clickhouse request failed reason=non_binary_body")
          {:error, :cold_unavailable}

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
