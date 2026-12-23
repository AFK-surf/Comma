defmodule SalixAgent.SessionHistory.Hot do
  @moduledoc "Transactional recent-history projection and continuous handoff positions."
  alias SalixStore.SessionHistoryRepo, as: Repo
  @states "agent_session_history_states"
  @docs "agent_session_history_documents"
  @first_window 128
  @min_window 32
  @max_window 512

  def state(agent, session) do
    case query(
           """
           SELECT indexed_through,cold_through,target_seq,checked_at<=now(),
             parked_cold_through IS NOT DISTINCT FROM cold_through
           FROM #{@states} WHERE agent_id=$1 AND session_id=$2
           """,
           [agent, session]
         ).rows do
      [[indexed, cold, target, ready, parked]] ->
        %{indexed: indexed, cold: cold, target: target, transfer_ready: ready, parked: parked}

      [] ->
        %{indexed: 0, cold: 0, target: 0, transfer_ready: false, parked: false}
    end
  end

  # The WHERE clause is the predicate of the partial index
  # agent_session_history_pending_work. A Session whose transfer is parked at
  # its cold frontier leaves the index until new records arrive.
  @pending """
  (target_seq>indexed_through OR
   (cold_through<GREATEST(indexed_through-256,0) AND cold_through IS DISTINCT FROM parked_cold_through))
  """

  def due(cursor \\ nil) do
    condition = if cursor, do: "AND (agent_id,session_id)>($1,$2)", else: ""

    candidates =
      query(
        """
        SELECT agent_id,session_id,target_seq>indexed_through OR checked_at<=now()
        FROM #{@states} WHERE #{@pending} #{condition}
        ORDER BY agent_id,session_id LIMIT 128
        """,
        cursor || []
      ).rows

    work = for [agent, session, true] <- candidates, do: [agent, session]
    cursor = if length(candidates) == 128, do: Enum.take(List.last(candidates), 2)
    {work, cursor}
  end

  def pending_part(agent, session, seq) do
    [[part]] =
      query(
        "SELECT coalesce(max(part)+1,0) FROM #{@docs} WHERE agent_id=$1 AND session_id=$2 AND seq=$3",
        [agent, session, seq]
      ).rows

    part
  end

  def append(agent, session, expected, through, documents) do
    transaction(fn ->
      lock(agent, session)
      if state(agent, session).indexed != expected, do: Repo.rollback(:stale)

      insert(agent, session, documents)

      query("UPDATE #{@states} SET indexed_through=$3 WHERE agent_id=$1 AND session_id=$2", [
        agent,
        session,
        through
      ])
    end)
  end

  defp insert(_agent, _session, []), do: :ok

  # One statement writes the whole batch. Labels travel as JSON text: a list
  # inside a Postgrex array parameter would read as a nested array.
  defp insert(agent, session, documents) do
    query(
      """
      INSERT INTO #{@docs} (agent_id,session_id,seq,part,text,kind,tool_name,label)
      SELECT $1,$2,d.seq,d.part,d.text,d.kind,d.tool_name,d.label::jsonb
      FROM unnest($3::bigint[],$4::integer[],$5::text[],$6::text[],$7::text[],$8::text[])
        AS d(seq,part,text,kind,tool_name,label)
      ON CONFLICT DO NOTHING
      """,
      [agent, session | Enum.map(~w(seq part text kind tool_name), &column(documents, &1))] ++
        [Enum.map(documents, &Jason.encode!(&1["label"]))]
    )
  end

  defp column(documents, key), do: Enum.map(documents, & &1[key])

  # Returns {position, rows, resume}. A text search scans seq windows newest
  # first until it has `limit` rows or spends its time budget. resume is the
  # {seq, part} to continue below, or nil when the hot range is exhausted.
  def snapshot(agent, session, search, ceiling, before_seq, before_part, limit) do
    snapshot_transaction(fn ->
      position = state(agent, session)

      if ceiling <= position.cold or {before_seq, before_part} <= {position.cold + 1, 0} do
        {position, [], nil}
      else
        deadline = SystemsClock.monotonic_time(:millisecond) + scan_budget_ms()
        scope = {agent, session, patterns(search), position.cold, ceiling, limit, deadline}
        {rows, resume} = scan(scope, {before_seq, before_part}, [], search && @first_window)
        {position, decode(rows), resume}
      end
    end)
  end

  # A listing reads only part 0 in primary-key order, so one query stops early.
  defp scan({agent, session, nil, floor, ceiling, limit, _}, {seq, part}, [], nil),
    do: {list_window(agent, session, floor, ceiling, {seq, part}, limit), nil}

  # A text match reads a bounded number of primary-key document parts per query
  # so wide multi-part records and large parked hot spans stay inside statement_timeout.
  defp scan(scope, before, acc, size) do
    {agent, session, pattern, floor, ceiling, limit, deadline} = scope
    started = SystemsClock.monotonic_time(:millisecond)

    {rows, scanned, next_before} =
      search_page(agent, session, pattern, floor, ceiling, before, size, limit - length(acc))

    now = SystemsClock.monotonic_time(:millisecond)
    acc = acc ++ rows

    cond do
      length(acc) >= limit or scanned < size or is_nil(next_before) -> {acc, nil}
      now >= deadline -> {acc, next_before}
      true -> scan(scope, next_before, acc, resize(size, now - started))
    end
  end

  def scan_budget_ms,
    do: SystemsRuntime.get_env(:salix_agent, :session_history_scan_budget_ms, 1_500)

  defp resize(size, elapsed) when elapsed < 50, do: min(size * 2, @max_window)
  defp resize(size, elapsed) when elapsed > 150, do: max(div(size, 2), @min_window)
  defp resize(size, _elapsed), do: size

  defp list_window(agent, session, floor, ceiling, {seq, part}, limit) do
    query(
      """
      SELECT seq,part,text,kind,tool_name,label FROM #{@docs}
      WHERE agent_id=$1 AND session_id=$2 AND seq>$3 AND seq<=$4
        AND (seq,part)<($5,$6) AND part=0
      ORDER BY seq DESC,part DESC LIMIT $7
      """,
      [agent, session, floor, ceiling, seq, part, limit]
    ).rows
  end

  defp search_page(agent, session, pattern, floor, ceiling, {seq, part}, batch_size, limit) do
    rows =
      query(
        """
        WITH page AS MATERIALIZED (
          SELECT seq,part,text,kind,tool_name,label FROM #{@docs}
          WHERE agent_id=$1 AND session_id=$2 AND seq>$3 AND seq<=$4
            AND (seq,part)<($5,$6)
          ORDER BY seq DESC,part DESC LIMIT $7
        ),
        bounds AS (
          SELECT count(*) AS scanned,
                 (SELECT seq FROM page ORDER BY seq ASC, part ASC LIMIT 1) AS last_seq,
                 (SELECT part FROM page ORDER BY seq ASC, part ASC LIMIT 1) AS last_part
          FROM page
        ),
        hits AS (
          SELECT seq,part,text,kind,tool_name,label FROM page
          WHERE kind<>'fact' AND text LIKE ALL($8::text[])
          ORDER BY seq DESC,part DESC LIMIT $9
        )
        SELECT h.seq,h.part,h.text,h.kind,h.tool_name,h.label,b.scanned,b.last_seq,b.last_part
        FROM bounds b
        LEFT JOIN hits h ON true
        ORDER BY h.seq DESC NULLS LAST, h.part DESC NULLS LAST
        """,
        [agent, session, floor, ceiling, seq, part, batch_size, pattern, limit]
      ).rows

    case rows do
      [[nil, _, _, _, _, _, scanned, last_seq, last_part]] ->
        {[], scanned, last_seq && {last_seq, last_part}}

      [[_, _, _, _, _, _, scanned, last_seq, last_part] | _] ->
        hits = Enum.map(rows, fn [s, p, t, k, tn, l, _, _, _] -> [s, p, t, k, tn, l] end)
        {hits, scanned, last_seq && {last_seq, last_part}}
    end
  end

  # Compaction summary rows that contain any term, newest first. The summaries
  # of one Session are few, so one bounded query reads them.
  def summaries(agent, session, kind, terms, ceiling, limit) do
    transaction(fn ->
      query(
        """
        SELECT seq,part,text,kind,tool_name,label FROM #{@docs}
        WHERE agent_id=$1 AND session_id=$2 AND seq<=$3 AND kind='fact' AND tool_name=$4
          AND text LIKE ANY($5::text[])
        ORDER BY seq DESC,part DESC LIMIT $6
        """,
        [agent, session, ceiling, kind, patterns(terms), limit]
      ).rows
      |> decode()
    end)
  end

  # The newest 256 indexed records stay hot. A position read without the row
  # lock can only make a visit skip work that the next discovery returns to.
  def transfer_due?(position),
    do:
      position.transfer_ready and not position.parked and
        transfer_ceiling(position) > position.cold

  defp transfer_ceiling(position), do: max(position.cold, position.indexed - 256)

  def transfer_batch(agent, session) do
    transaction(fn ->
      lock(agent, session)
      position = state(agent, session)
      ceiling = transfer_ceiling(position)

      if not transfer_due?(position) do
        {position.cold, position.cold, []}
      else
        rows =
          query(
            """
            SELECT seq,part,text,kind,tool_name,label FROM #{@docs}
            WHERE agent_id=$1 AND session_id=$2 AND seq>$3 AND seq<=$4
            ORDER BY seq,part LIMIT 129
            """,
            [agent, session, position.cold, ceiling]
          ).rows

        # Never hand off a partial record. A very large record stays in PG.
        through =
          if length(rows) > 128, do: max(position.cold, hd(List.last(rows)) - 1), else: ceiling

        # A record of more than 128 parts at the frontier never moves, and
        # cold_through stays below it. Park the transfer at this frontier so
        # discovery stops returning the Session.
        if through == position.cold, do: park(agent, session, position.cold)

        {position.cold, through, rows |> Enum.filter(&(hd(&1) <= through)) |> decode()}
      end
    end)
  end

  defp park(agent, session, cold),
    do:
      query(
        "UPDATE #{@states} SET parked_cold_through=$3 WHERE agent_id=$1 AND session_id=$2",
        [agent, session, cold]
      )

  # A failed confirmation keeps the hot rows and shares its retry time across pods.
  # The captured frontier prevents an older failure from delaying newer progress.
  def defer_transfer(agent, session, expected) do
    query(
      "UPDATE #{@states} SET checked_at=now()+interval '5 seconds' WHERE agent_id=$1 AND session_id=$2 AND cold_through=$3",
      [agent, session, expected]
    )

    :ok
  end

  def release(agent, session, expected, through) do
    transaction(fn ->
      lock(agent, session)
      if state(agent, session).cold != expected, do: Repo.rollback(:stale)

      query(
        "UPDATE #{@states} SET cold_through=$3,checked_at=now() WHERE agent_id=$1 AND session_id=$2",
        [
          agent,
          session,
          through
        ]
      )

      query("DELETE FROM #{@docs} WHERE agent_id=$1 AND session_id=$2 AND seq<=$3", [
        agent,
        session,
        through
      ])
    end)
  end

  @doc """
  Deletes up to `limit` hot-history state rows for `agent_id` (cascading their
  `agent_session_history_documents` rows) using the `(agent_id, session_id)`
  primary key. Bounded by the module's short transaction timeouts so erasure
  never blocks hot session reads/writes.
  """
  @spec delete_agent_batch(String.t(), keyword()) ::
          {:ok, %{deleted: non_neg_integer(), remaining?: boolean()}} | {:error, term()}
  def delete_agent_batch(agent_id, opts \\ [])

  def delete_agent_batch(agent_id, opts)
      when is_binary(agent_id) and agent_id != "" and is_list(opts) do
    limit = Keyword.get(opts, :limit, 100) |> max(1) |> min(500)
    repo = if SystemsRuntime.Proc.whereis(Repo), do: Repo, else: SalixStore.Repo

    repo.transaction(
      fn ->
        Ecto.Adapters.SQL.query!(repo, "SET LOCAL statement_timeout='500ms'", [],
          timeout: 2_000,
          log: false
        )

        Ecto.Adapters.SQL.query!(repo, "SET LOCAL lock_timeout='100ms'", [],
          timeout: 2_000,
          log: false
        )

        %{num_rows: deleted} =
          Ecto.Adapters.SQL.query!(
            repo,
            """
            WITH doomed AS (
              SELECT agent_id, session_id
              FROM #{@states}
              WHERE agent_id = $1
              ORDER BY session_id
              LIMIT $2
            )
            DELETE FROM #{@states} AS s
            USING doomed
            WHERE s.agent_id = doomed.agent_id AND s.session_id = doomed.session_id
            """,
            [agent_id, limit],
            timeout: 2_000,
            log: false
          )

        %{deleted: deleted, remaining?: deleted >= limit}
      end,
      timeout: 5_000
    )
  end

  defp lock(agent, session),
    do:
      query(
        "SELECT indexed_through FROM #{@states} WHERE agent_id=$1 AND session_id=$2 FOR UPDATE",
        [agent, session]
      )

  defp decode(rows),
    do: Enum.map(rows, &Map.new(Enum.zip(~w(seq part text kind tool_name label), &1)))

  # A text search lists every term; a row matches when it contains all of them.
  # LIKE's default escape character is the backslash.
  defp patterns(nil), do: nil
  defp patterns(terms), do: Enum.map(terms, &pattern/1)

  defp pattern(text),
    do:
      "%" <>
        (text
         |> String.replace("\\", "\\\\")
         |> String.replace("%", "\\%")
         |> String.replace("_", "\\_")) <> "%"

  def transaction(fun), do: run_transaction([], fun)

  # A read-only repeatable-read snapshot keeps the boundary and document reads
  # mutually consistent without holding a row lock across text scans.
  defp snapshot_transaction(fun),
    do: run_transaction(["SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY"], fun)

  defp run_transaction(setup, fun) do
    Repo.transaction(
      fn ->
        Enum.each(setup, &query(&1, []))
        query("SET LOCAL statement_timeout='500ms'", [])
        query("SET LOCAL lock_timeout='100ms'", [])
        fun.()
      end,
      timeout: 5_000
    )
  end

  defp query(sql, params),
    do: Ecto.Adapters.SQL.query!(Repo, sql, params, timeout: 2_000, log: false)
end
