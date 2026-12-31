defmodule SalixAnalytics.SlackSemanticIndex do
  @moduledoc """
  Bounded Slack text/media-vector transport and index helpers outside production.
  No ingestion or readiness dependency. See `docs/storage-search.md`.
  Transport uses Req and dedicated Finch pools: three connections per host,
  six for the configured GPU origin. No retries, redirects, dynamic hosts or
  shared ordinary HTTP capacity.
  """

  require Logger

  @source_path Path.expand("../../priv/slack_semantic/source.sql", __DIR__)
  @external_resource @source_path
  @source File.read!(@source_path)
  @max_body 2 * 1024 * 1024

  # runtime.exs supplies the existing COMMA_ENVIRONMENT; no JSON activation field.
  # The protocol models describe this active, non-production service.
  def active?, do: config()[:environment] in ~w(local development dev test staging)

  def children do
    if active?(),
      do: [
        {Oban, SalixAnalytics.SlackSemanticQueue.oban_options()},
        SalixAnalytics.SlackSemanticQueue,
        {Finch, name: __MODULE__.HTTP, pools: http_pools()},
        SalixAnalytics.SlackSemanticIndexer
      ],
      else: []
  end

  defp http_pools do
    options = [size: 3, count: 1, conn_opts: [transport_opts: [timeout: 1000]]]
    defaults = %{default: options}
    url = config()[:url] || ""

    # Four foreground requests plus one text and one file worker per Pod.
    # Invalid optional GPU configuration must not prevent Comma from starting.
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        Map.put(defaults, url, Keyword.put(options, :size, 6))

      _ ->
        defaults
    end
  end

  @doc false
  def observe(operation, started, outcome) do
    SystemsRuntime.Telemetry.execute(
      [:salix, :operation, :stop],
      %{duration: SystemsClock.monotonic_time() - started},
      %{
        component: "salix_analytics",
        operation: operation,
        outcome: outcome,
        surface: SystemsObservability.Context.current_surface()
      }
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp config, do: SystemsRuntime.get_env(:salix_analytics, :slack_semantic_search, [])

  @doc false
  def source_sql(database), do: String.replace(@source, "{{database}}", database)

  @doc false
  def query(sql, params, limit, budget \\ []) do
    {ch, database} = database_config()

    read_rows(
      ch,
      String.replace(sql, "{{database}}", database),
      params,
      limit,
      budget
      |> Keyword.put(:max_result_rows, limit)
      |> Keyword.put(:multipart_params, true)
      |> Keyword.put_new(:pool_timeout, 500)
    )
  end

  @doc false
  def insert_search_component(component) do
    {ch, database} = database_config()

    sql =
      "INSERT INTO #{database}.slack_message_search_components SETTINGS async_insert=0 FORMAT JSONEachRow\n" <>
        Jason.encode!(component) <> "\n"

    case post(ch[:base_url], body: sql, headers: ch_headers(ch)) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc false
  def execute_search_sql(sql, params) do
    {ch, database} = database_config()

    case post(ch[:base_url],
           body: String.replace(sql, "{{database}}", database),
           params: params,
           headers: ch_headers(ch)
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc false
  def initialize_source_ids(table, part, offset) when table in [:messages, :payloads] do
    {ch, database} = database_config()
    start = div(offset, 5000) * 5000
    # These literals are generated once for this request. An uncertain outcome
    # may be retried with fresh IDs because the mutation only fills zero cells.
    # The exact physical part/offset fence prevents assigning an old literal
    # to different content after an insert or merge. No source text is read.
    ids = Enum.map_join(1..5000, ",", fn _ -> "'" <> SystemsRuntime.Proc.uuid() <> "'" end)
    part = part |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")
    name = if table == :messages, do: "slack_messages", else: "slack_message_payloads"

    sql = """
    ALTER TABLE #{database}.#{name}
    UPDATE source_write_id = arrayElement(arrayMap(x -> toUUID(x), [#{ids}]), _part_offset - #{start} + 1)
    WHERE _part='#{part}' AND _part_offset >= #{start} AND _part_offset < #{start + 5000}
      AND source_write_id=toUUID('00000000-0000-0000-0000-000000000000')
    SETTINGS mutations_sync=1
    """

    case post(ch[:base_url], body: sql, headers: ch_headers(ch)) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc false
  def embed(text, opts \\ []) do
    cfg = config()
    background = Keyword.get(opts, :background, false)

    with {:ok, body} <-
           post(
             cfg[:url],
             [
               json: %{
                 text: text,
                 background: background,
                 live: Keyword.get(opts, :live, false)
               },
               headers: [
                 {"cf-access-client-id", cfg[:client_id]},
                 {"cf-access-client-secret", cfg[:client_secret]}
               ]
             ],
             if(background, do: 50, else: 500),
             if(background, do: :semantic_unavailable, else: :semantic_busy)
           ),
         {:ok, %{"embedding" => vector}} <- Jason.decode(body),
         true <- valid_vector?(vector) do
      {:ok, vector}
    else
      {:error, :semantic_busy} = error -> error
      _ -> {:error, :semantic_unavailable}
    end
  end

  @doc false
  def message_page(scope, before_timestamp) do
    {ch, database} = database_config()

    # Read only the physical sorting key, in reverse order. No FINAL, payload
    # join or missing-index predicate: poison or pending jobs cannot trap the
    # cursor on the newest page. Duplicate versions share one message job.
    sql = """
    SELECT message_ts_us FROM #{database}.slack_messages
    PREWHERE tenant_id = {tenant_id:String} AND workspace_id = {workspace_id:String}
      AND channel_id = {channel_id:String} AND message_ts_us < {latest:UInt64}
    ORDER BY message_ts_us DESC LIMIT 20 FORMAT JSONEachRow
    """

    # Multiple monthly parts each read a small key granule. These rows have
    # no payloads/vectors; cap bytes more tightly while allowing sparse parts.
    key_budget = [max_rows_to_read: 1_048_576, max_bytes_to_read: 8 * 1024 * 1024]

    with {:ok, rows} <-
           read_rows(ch, sql, scope_params(scope, 0, before_timestamp), 20, key_budget),
         do: {:ok, Enum.uniq_by(rows, & &1["message_ts_us"])}
  end

  @doc false
  def source_document(scope, timestamp) do
    {ch, database} = database_config()

    sql = "SELECT * FROM (#{source_sql(database)}) WHERE NOT deleted LIMIT 1 FORMAT JSONEachRow"
    read_rows(ch, sql, scope_params(scope, timestamp, timestamp + 1), 1)
  end

  @doc false
  def media(path, mime, opts \\ []) do
    cancelled = Keyword.get(opts, :cancelled, fn -> false end)

    result =
      SalixAnalytics.SlackSemanticUpload.run(
        path,
        mime,
        config(),
        &consume_media(&1, &2, cancelled),
        cancelled: cancelled
      )

    if cancelled.(), do: {:error, :preempted}, else: result
  end

  @encode_wait_ms 2500
  @query_wait_ms 3500
  @media_wait_ms 15_000

  defp consume_media(url, headers, cancelled) do
    deadline = SystemsClock.monotonic_time(:millisecond) + 1_210_000

    with {:ok, %{status: 200, body: body, private: private}} <-
           bounded_post(
             url,
             [
               headers: headers,
               finch: __MODULE__.HTTP,
               retry: false,
               redirect: false,
               decode_body: false,
               receive_timeout: SystemsClock.timeout(@media_wait_ms),
               pool_timeout: 50,
               into: fn chunk, acc ->
                 if cancelled.(),
                   do: {:halt, acc},
                   else: collect(chunk, acc, deadline, 8 * 1024 * 1024)
               end
             ],
             @media_wait_ms
           ),
         nil <- private[:semantic_overflow],
         rows = body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1),
         :ok <-
           if(Enum.any?(rows, &(&1["error"] == "unsupported_media")),
             do: {:error, :unsupported_attachment},
             else: :ok
           ),
         %{"complete" => true, "units" => count} <- List.last(rows),
         units = for(%{"unit" => unit} <- rows, do: unit),
         true <- count == length(units) and count <= 1024,
         true <- Enum.all?(units, &valid_unit?/1),
         false <- Enum.any?(rows, &Map.has_key?(&1, "error")) do
      {:ok, units}
    else
      {:error, :unsupported_attachment} = error -> error
      _ -> {:error, :semantic_unavailable}
    end
  rescue
    _ -> {:error, :semantic_unavailable}
  end

  defp valid_unit?(unit) do
    unit["content_kind"] in ~w(image video_segment ocr_text asr_transcript document_text) and
      is_binary(unit["text"]) and byte_size(unit["text"]) <= 1600 and
      is_integer(unit["page"]) and unit["page"] in 0..500 and
      is_integer(unit["segment_start_ms"]) and is_integer(unit["segment_end_ms"]) and
      unit["segment_start_ms"] >= 0 and unit["segment_end_ms"] >= unit["segment_start_ms"] and
      unit["segment_end_ms"] <= 10_800_000 and valid_vector?(unit["embedding"])
  end

  defp database_config do
    ch = SystemsRuntime.get_env(:salix_analytics, :clickhouse, [])

    database =
      ch[:database] || (ch[:table] || "salix_analytics.events") |> String.split(".") |> hd()

    if not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, database), do: raise(ArgumentError)
    {ch, database}
  end

  defp valid_vector?(vector) when is_list(vector) and length(vector) == 256 do
    Enum.all?(vector, &(is_number(&1) and abs(&1) <= 1.001)) and
      abs(Enum.reduce(vector, 0.0, &(&1 * &1 + &2)) - 1.0) < 0.01
  end

  defp valid_vector?(_), do: false

  defp scope_params(scope, oldest, latest) do
    [
      param_tenant_id: scope["tenant_id"],
      param_workspace_id: scope["workspace_id"],
      param_channel_id: scope["channel_id"],
      param_oldest: oldest,
      param_latest: latest
    ]
  end

  defp read_rows(ch, sql, params, count, budget \\ []) do
    settings = [
      output_format_json_quote_64bit_integers: 0,
      join_use_nulls: 0,
      max_rows_to_read: Keyword.get(budget, :max_rows_to_read, 65_536),
      max_bytes_to_read: Keyword.get(budget, :max_bytes_to_read, 64 * 1024 * 1024),
      max_memory_usage: Keyword.get(budget, :max_memory_usage, 128 * 1024 * 1024),
      max_execution_time: Keyword.get(budget, :max_execution_time, 2),
      max_threads: Keyword.get(budget, :max_threads, 1),
      # Canonical/legacy month keys and the independent search's tenant
      # bucket are immutable. Versions cannot cross these partitions.
      # This lets FINAL prune irrelevant months before enforcing row limits.
      do_not_merge_across_partitions_select_final: 1,
      max_result_rows: Keyword.get(budget, :max_result_rows, 40),
      max_result_bytes: @max_body,
      read_overflow_mode: "throw",
      result_overflow_mode: "throw",
      timeout_overflow_mode: "throw"
    ]

    request_opts =
      if Keyword.get(budget, :multipart_params, false) do
        {bound_params, extra_query_params} =
          Enum.split_with(params, fn {key, _} -> String.starts_with?(to_string(key), "param_") end)

        {body, content_type} = multipart_body(sql, bound_params)

        [
          body: body,
          params: extra_query_params ++ settings,
          headers: [content_type | ch_headers(ch)]
        ]
      else
        [body: sql, params: params ++ settings, headers: ch_headers(ch)]
      end

    with {:ok, body} <-
           post(
             ch[:base_url],
             request_opts,
             Keyword.get(budget, :pool_timeout, 50),
             :semantic_unavailable,
             Keyword.get(budget, :query_wait_ms, @query_wait_ms)
           ),
         {:ok, rows} <- decode_rows(body),
         true <- length(rows) <= count do
      {:ok, rows}
    else
      {:error, _} = error -> error
      _ -> {:error, :semantic_unavailable}
    end
  end

  defp multipart_body(sql, params) do
    boundary = "----salix-ch-" <> SystemsRuntime.Proc.uuid()

    parts =
      [{"query", sql} | Enum.map(params, fn {k, v} -> {to_string(k), to_string(v)} end)]
      |> Enum.map(fn {name, value} ->
        [
          "--",
          boundary,
          "\r\nContent-Disposition: form-data; name=\"",
          name,
          "\"\r\n\r\n",
          value,
          "\r\n"
        ]
      end)

    body = IO.iodata_to_binary([parts, "--", boundary, "--\r\n"])
    {body, {"content-type", "multipart/form-data; boundary=#{boundary}"}}
  end

  defp decode_rows(body) do
    body
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, rows} ->
      case Jason.decode(line) do
        {:ok, %{"exception" => text}} when is_binary(text) -> {:halt, classify_error(text)}
        {:ok, row} -> {:cont, {:ok, [row | rows]}}
        _ -> {:halt, classify_error(line)}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp ch_headers(ch),
    do: [{"x-clickhouse-user", ch[:user] || "default"}, {"x-clickhouse-key", ch[:password] || ""}]

  # The answer is awaited on SystemsClock, so a test's clock can expire a
  # stalled service; the receive timeout stays as the socket bound. Extra Req
  # options (a test plug) come from the `:slack_semantic_search` config.
  defp bounded_post(url, opts, wait_ms) do
    opts = Keyword.merge(opts, config()[:req_options] || [])

    case SystemsClock.run_bounded(fn -> Req.post(url, opts) end, wait_ms) do
      {:ok, response} -> response
      _exit_or_timeout -> {:error, :timeout}
    end
  end

  defp post(
         url,
         opts,
         pool_timeout \\ 50,
         busy_error \\ :semantic_unavailable,
         wait_ms \\ @encode_wait_ms
       ) do
    deadline = SystemsClock.monotonic_time(:millisecond) + wait_ms

    opts =
      opts ++
        [
          finch: __MODULE__.HTTP,
          retry: false,
          redirect: false,
          decode_body: false,
          receive_timeout: SystemsClock.timeout(wait_ms),
          pool_timeout: pool_timeout,
          into: fn chunk, acc -> collect(chunk, acc, deadline) end
        ]

    case bounded_post(url, opts, wait_ms) do
      {:ok, %{status: 200, body: body, private: private}} ->
        if private[:semantic_overflow], do: {:error, :semantic_unavailable}, else: {:ok, body}

      {:ok, %{status: 429}} when busy_error == :semantic_busy ->
        {:error, busy_error}

      {:ok, %{body: body}} when is_binary(body) ->
        classify_error(body)

      _ ->
        {:error, :semantic_unavailable}
    end
  end

  defp classify_error(body) do
    # ClickHouse 25.3 formats exceptions as JSON even for a failed HTTP
    # response; newer servers may send plain text. Errors can also terminate
    # an already-started 200 response. Never consume its partial rows.
    text =
      case Jason.decode(body) do
        {:ok, %{"exception" => text}} when is_binary(text) -> text
        _ -> body
      end

    code =
      case Regex.run(~r/\ACode:\s*(\d+)\./, String.trim_leading(text)) do
        [_, digits] -> digits
        _ -> nil
      end

    result =
      if code in ~w(158 159 160 241 307),
        do: {:error, :read_over_budget},
        else: {:error, :semantic_unavailable}

    if code do
      Logger.warning(
        "slack_semantic_index clickhouse error code=#{code} outcome=#{elem(result, 1)}"
      )
    end

    result
  end

  defp collect(chunk, acc, deadline, max_body \\ @max_body)

  defp collect({:data, data}, {request, response}, deadline, max_body) do
    body = response.body || ""

    if byte_size(body) + byte_size(data) > max_body or
         SystemsClock.monotonic_time(:millisecond) > deadline do
      {:halt,
       {request, %{response | private: Map.put(response.private, :semantic_overflow, true)}}}
    else
      {:cont, {request, %{response | body: body <> data}}}
    end
  end
end
