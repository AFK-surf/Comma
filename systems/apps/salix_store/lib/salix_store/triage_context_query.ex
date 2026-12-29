defmodule SalixStore.TriageContextQuery do
  @moduledoc false

  alias SalixStore.Repo

  @ctx_cols "entry_id, kind, state, payload, next_check_at, resolved_at, extract(epoch FROM inserted_at) * 1000, extract(epoch FROM updated_at) * 1000, updated_at"
  @raw_cols "entry_id, kind, state, payload, next_check_at, resolved_at, inserted_at, updated_at"
  @no_ch "AND COALESCE(payload->>'knowledge_scope', '') <> 'channel'"
  @ch_join "JOIN auth a ON c.tenant_id = a.tenant_id AND c.provider = a.provider AND c.connect_id = a.connect_id AND c.chat_id = a.chat_id AND c.authority_generation = a.authority_generation AND c.project_id = a.project_id"
  @ch_fallback "AND NOT EXISTS (SELECT 1 FROM triage_context_entries t WHERE t.project_id = c.project_id AND t.state = 'active' AND t.payload->>'knowledge_scope' = 'project' AND t.kind = c.kind AND lower(btrim(COALESCE(t.payload->>'subject', ''))) = lower(btrim(COALESCE(c.payload->>'subject', ''))))"

  def pinned_context_query(pid, ids, k, s, %{} = ch) do
    tail = "SELECT #{@ctx_cols} FROM pinned_all ORDER BY entry_id ASC"
    ch_query(ch, 5, [pid, ids, k, s], pinned_union_cte("$2", "$3", "$4"), tail)
  end

  def pinned_context_query(pid, ids, k, s, nil) do
    {"SELECT #{@ctx_cols} FROM triage_context_entries WHERE project_id = $1 AND state = 'active' AND entry_id = ANY($2::text[]) AND ($3::text[] IS NULL OR kind = ANY($3::text[])) AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[])) #{@no_ch} ORDER BY entry_id",
     [pid, ids, k, s]}
  end

  def active_context_query(
        pid,
        lim,
        k,
        s,
        channel,
        due_before \\ nil,
        due_after \\ nil,
        after_cursor \\ nil
      )

  def active_context_query(pid, lim, k, s, %{} = ch, nil, nil, nil) do
    tail =
      "SELECT #{@ctx_cols} FROM relevant_all ORDER BY updated_at DESC, entry_id DESC LIMIT $2"

    ch_query(ch, 5, [pid, lim, k, s], active_union_ctes("$2", "$3", "$4"), tail)
  end

  def active_context_query(pid, lim, k, s, nil, nil, nil, nil) do
    {"SELECT #{@ctx_cols} FROM triage_context_entries WHERE project_id = $1 AND state = 'active' AND ($3::text[] IS NULL OR kind = ANY($3::text[])) AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[])) #{@no_ch} ORDER BY updated_at DESC, entry_id DESC LIMIT $2",
     [pid, lim, k, s]}
  end

  def active_context_query(
        pid,
        lim,
        k,
        s,
        nil,
        nil,
        nil,
        {:recent, %DateTime{} = before_updated_at, before_entry_id}
      )
      when is_binary(before_entry_id) do
    {"SELECT #{@ctx_cols} FROM triage_context_entries WHERE project_id = $1 AND state = 'active' AND ($3::text[] IS NULL OR kind = ANY($3::text[])) AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[])) #{@no_ch} AND (updated_at, entry_id) < ($5, $6) ORDER BY updated_at DESC, entry_id DESC LIMIT $2",
     [pid, lim, k, s, before_updated_at, before_entry_id]}
  end

  def active_context_query(pid, lim, k, s, nil, %DateTime{} = due_before, nil, nil) do
    {"SELECT #{@ctx_cols} FROM triage_context_entries WHERE project_id = $1 AND state = 'active' AND kind = 'follow_up' AND ($3::text[] IS NULL OR kind = ANY($3::text[])) AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[])) #{@no_ch} AND next_check_at IS NOT NULL AND next_check_at <= $5 ORDER BY next_check_at ASC, entry_id ASC LIMIT $2",
     [pid, lim, k, s, due_before]}
  end

  def active_context_query(
        pid,
        lim,
        k,
        s,
        nil,
        %DateTime{} = due_before,
        nil,
        {:due, %DateTime{} = after_next_check_at, after_entry_id}
      )
      when is_binary(after_entry_id) do
    {"SELECT #{@ctx_cols} FROM triage_context_entries WHERE project_id = $1 AND state = 'active' AND kind = 'follow_up' AND ($3::text[] IS NULL OR kind = ANY($3::text[])) AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[])) #{@no_ch} AND next_check_at IS NOT NULL AND next_check_at <= $5 AND (next_check_at, entry_id) > ($6, $7) ORDER BY next_check_at ASC, entry_id ASC LIMIT $2",
     [pid, lim, k, s, due_before, after_next_check_at, after_entry_id]}
  end

  def active_context_query(
        pid,
        lim,
        k,
        s,
        nil,
        %DateTime{} = due_before,
        %DateTime{} = due_after,
        nil
      ) do
    {"SELECT #{@ctx_cols} FROM triage_context_entries WHERE project_id = $1 AND state = 'active' AND kind = 'follow_up' AND ($3::text[] IS NULL OR kind = ANY($3::text[])) AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[])) #{@no_ch} AND next_check_at IS NOT NULL AND next_check_at >= $6 AND next_check_at <= $5 ORDER BY next_check_at ASC, entry_id ASC LIMIT $2",
     [pid, lim, k, s, due_before, due_after]}
  end

  def combined_active_context_query(pid, lim, ids, k, s, %{} = ch) do
    ctes = "#{pinned_union_cte("$3", "$4", "$5")}, #{active_union_ctes("$2", "$4", "$5")}"
    ch_query(ch, 6, [pid, lim, ids, k, s], ctes, combined_sql("updated_at DESC, entry_id DESC"))
  end

  def combined_matching_context_query(p, l, t, ids, k, s, %{} = ch, now \\ SystemsClock.utc_now()) do
    ctes =
      "#{pinned_union_cte("$4", "$5", "$6")}, #{matching_union_ctes("$2", "$3", "$5", "$6", "$7")}"

    tail = combined_sql("score DESC, hits DESC, updated_at DESC, entry_id DESC")
    ch_query(ch, 8, [p, l, t, ids, k, s, now], ctes, tail)
  end

  def matching_context_query(
        pid,
        lim,
        terms,
        k,
        s,
        channel,
        now \\ SystemsClock.utc_now(),
        due_before \\ nil
      )

  def matching_context_query(pid, lim, terms, k, s, %{} = ch, now, nil) do
    ctes = matching_union_ctes("$2", "$3", "$4", "$5", "$6")

    tail =
      "SELECT #{@ctx_cols} FROM relevant_all ORDER BY score DESC, hits DESC, updated_at DESC, entry_id DESC LIMIT $2"

    ch_query(ch, 7, [pid, lim, terms, k, s, now], ctes, tail)
  end

  def matching_context_query(pid, lim, terms, k, s, nil, now, due_before) do
    {due_sql, params} =
      case due_before do
        %DateTime{} = dt ->
          {" AND kind = 'follow_up' AND next_check_at IS NOT NULL AND next_check_at <= $7",
           [pid, lim, terms, k, s, now, dt]}

        nil ->
          {"", [pid, lim, terms, k, s, now]}
      end

    {"WITH candidates AS (SELECT entry_id, kind, updated_at, payload->>'evidence_at_ms' AS evidence_at_ms, search_terms, triage_context_search_terms(coalesce(payload->>'subject', '')) AS subject_terms, matched.hits FROM triage_context_entries, LATERAL (SELECT count(*) AS hits FROM unnest($3::text[]) AS term WHERE term = ANY(search_terms)) AS matched WHERE project_id = $1 AND state = 'active' AND search_terms && $3::text[] AND matched.hits >= LEAST(2, cardinality($3::text[])) AND ($4::text[] IS NULL OR kind = ANY($4::text[])) AND ($5::text[] IS NULL OR payload->>'knowledge_scope' = ANY($5::text[])) #{@no_ch}#{due_sql}), term_df AS MATERIALIZED (SELECT term, count(*) AS df FROM candidates, LATERAL unnest($3::text[]) AS term WHERE term = ANY(candidates.search_terms) GROUP BY term), scored AS (SELECT c.entry_id, c.updated_at, c.hits, #{weighted_score_sql("$6")} AS score FROM candidates c), top_ids AS (SELECT entry_id, updated_at, hits, score FROM scored ORDER BY score DESC, hits DESC, updated_at DESC, entry_id DESC LIMIT $2) SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at, extract(epoch FROM t.inserted_at) * 1000, extract(epoch FROM t.updated_at) * 1000, t.updated_at FROM top_ids JOIN triage_context_entries t ON t.project_id = $1 AND t.entry_id = top_ids.entry_id ORDER BY top_ids.score DESC, top_ids.hits DESC, top_ids.updated_at DESC, top_ids.entry_id DESC",
     params}
  end

  def query_terms(query) do
    sql =
      "SELECT coalesce(array_agg(term ORDER BY ascii, first_at, term), ARRAY[]::text[]) FROM (SELECT term, ascii, first_at, row_number() OVER (PARTITION BY ascii ORDER BY first_at, term) AS rank FROM (SELECT term, term ~ '^[a-z0-9_]+$' AS ascii, strpos(lower($1), term) AS first_at FROM unnest(triage_context_search_terms($1)) AS term) AS split) AS ranked WHERE (ascii AND rank <= 24) OR (NOT ascii AND rank <= 48)"

    case Repo.query(sql, [query]) do
      {:ok, %{rows: [[terms]]}} -> {:ok, terms}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp weighted_score_sql(p_now) do
    eff =
      "CASE WHEN c.evidence_at_ms ~ '^[0-9]{12,15}$' THEN LEAST(c.updated_at, to_timestamp((c.evidence_at_ms)::double precision / 1000.0)) ELSE c.updated_at END"

    age = "GREATEST(0.0, extract(epoch FROM (#{p_now}::timestamptz - (#{eff}))) / 86400.0)"

    mult =
      "CASE c.kind WHEN 'decision' THEN 1.5 / (1.0 + #{age} / 180.0) WHEN 'follow_up' THEN 1.25 / (1.0 + #{age} / 30.0) ELSE 1.0 / (1.0 + #{age} / 14.0) END"

    "COALESCE((SELECT sum((CASE WHEN t.term = ANY(c.subject_terms) THEN 2.0 ELSE 1.0 END) / (1.0 + t.df)) FROM term_df t WHERE t.term = ANY(c.search_terms)), 0.0) * (#{mult})"
  end

  defp combined_sql(ord),
    do:
      "SELECT #{@ctx_cols} FROM (SELECT 1 AS bucket, row_number() OVER (ORDER BY entry_id ASC) AS rn, #{@raw_cols} FROM pinned_all UNION ALL SELECT 2 AS bucket, row_number() OVER (ORDER BY #{ord}) AS rn, #{@raw_cols} FROM relevant_all) merged ORDER BY bucket ASC, rn ASC"

  defp ch_query(ch, i, base, ctes, tail) do
    {s_tbl, c_tbl} =
      if ch.provider == "slack",
        do: {"slack_group_triage_sources", "slack_group_triage_chats"},
        else: {"lark_suite_triage_sources", "lark_suite_triage_chats"}

    auth =
      "auth AS (SELECT s.tenant_id, s.provider, s.connect_id, c.chat_id, c.authority_generation, c.knowledge_project_id AS project_id FROM #{s_tbl} s JOIN #{c_tbl} c ON c.tenant_id = s.tenant_id AND c.provider = s.provider AND c.connect_id = s.connect_id WHERE s.tenant_id = $#{i} AND s.provider = $#{i + 1} AND s.connect_id = $#{i + 2} AND c.chat_id = $#{i + 3} AND s.enabled = true AND s.retired_at IS NULL AND c.enabled = true AND c.knowledge_project_id = $1 AND c.authority_generation = $#{i + 4} AND c.authority_generation > 0 LIMIT 1)"

    {"WITH #{auth}, #{ctes} #{tail}",
     base ++ [ch.tenant_id, ch.provider, ch.connect_id, ch.chat_id, ch.authority_generation]}
  end

  defp pinned_union_cte(p_ids, p_k, p_s),
    do:
      "pinned_all AS (SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at, t.inserted_at, t.updated_at FROM triage_context_entries t WHERE EXISTS (SELECT 1 FROM auth) AND t.project_id = $1 AND t.state = 'active' AND t.entry_id = ANY(#{p_ids}::text[]) AND (#{p_k}::text[] IS NULL OR t.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR t.payload->>'knowledge_scope' = ANY(#{p_s}::text[])) AND COALESCE(t.payload->>'knowledge_scope', '') <> 'channel' UNION ALL SELECT c.entry_id, c.kind, c.state, c.payload, NULL::timestamptz AS next_check_at, c.resolved_at, c.inserted_at, c.updated_at FROM triage_channel_context_entries c #{@ch_join} WHERE c.state = 'active' AND c.entry_id = ANY(#{p_ids}::text[]) AND (#{p_k}::text[] IS NULL OR c.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR 'channel' = ANY(#{p_s}::text[])) #{@ch_fallback})"

  defp active_union_ctes(p_lim, p_k, p_s),
    do:
      "proj_rows AS (SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at, t.inserted_at, t.updated_at FROM triage_context_entries t WHERE EXISTS (SELECT 1 FROM auth) AND t.project_id = $1 AND t.state = 'active' AND (#{p_k}::text[] IS NULL OR t.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR t.payload->>'knowledge_scope' = ANY(#{p_s}::text[])) AND COALESCE(t.payload->>'knowledge_scope', '') <> 'channel' ORDER BY t.updated_at DESC, t.entry_id DESC LIMIT #{p_lim}), ch_rows AS (SELECT c.entry_id, c.kind, c.state, c.payload, NULL::timestamptz AS next_check_at, c.resolved_at, c.inserted_at, c.updated_at FROM triage_channel_context_entries c #{@ch_join} WHERE c.state = 'active' AND (#{p_k}::text[] IS NULL OR c.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR 'channel' = ANY(#{p_s}::text[])) #{@ch_fallback} ORDER BY c.updated_at DESC, c.entry_id DESC LIMIT #{p_lim}), relevant_all AS (SELECT * FROM (SELECT * FROM proj_rows UNION ALL SELECT * FROM ch_rows) u ORDER BY updated_at DESC, entry_id DESC LIMIT #{p_lim})"

  defp matching_union_ctes(p_lim, p_t, p_k, p_s, p_now),
    do:
      "proj_cand AS (SELECT 'p'::text AS src, t.entry_id, t.kind, t.updated_at, t.payload->>'evidence_at_ms' AS evidence_at_ms, triage_context_search_terms(coalesce(t.payload->>'subject', '')) AS subject_terms, t.search_terms, matched.hits FROM triage_context_entries t, LATERAL (SELECT count(*) AS hits FROM unnest(#{p_t}::text[]) AS term WHERE term = ANY(t.search_terms)) AS matched WHERE EXISTS (SELECT 1 FROM auth) AND t.project_id = $1 AND t.state = 'active' AND t.search_terms && #{p_t}::text[] AND matched.hits >= LEAST(2, cardinality(#{p_t}::text[])) AND (#{p_k}::text[] IS NULL OR t.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR t.payload->>'knowledge_scope' = ANY(#{p_s}::text[])) AND COALESCE(t.payload->>'knowledge_scope', '') <> 'channel'), ch_cand AS (SELECT 'c'::text AS src, c.entry_id, c.kind, c.updated_at, c.payload->>'evidence_at_ms' AS evidence_at_ms, triage_context_search_terms(coalesce(c.payload->>'subject', '')) AS subject_terms, c.search_terms, matched.hits FROM triage_channel_context_entries c #{@ch_join}, LATERAL (SELECT count(*) AS hits FROM unnest(#{p_t}::text[]) AS term WHERE term = ANY(c.search_terms)) AS matched WHERE c.state = 'active' AND c.search_terms && #{p_t}::text[] AND matched.hits >= LEAST(2, cardinality(#{p_t}::text[])) AND (#{p_k}::text[] IS NULL OR c.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR 'channel' = ANY(#{p_s}::text[])) #{@ch_fallback}), all_cand AS (SELECT * FROM proj_cand UNION ALL SELECT * FROM ch_cand), term_df AS MATERIALIZED (SELECT term, count(*) AS df FROM all_cand, LATERAL unnest(#{p_t}::text[]) AS term WHERE term = ANY(all_cand.search_terms) GROUP BY term), scored AS (SELECT c.src, c.entry_id, c.updated_at, c.hits, #{weighted_score_sql(p_now)} AS score FROM all_cand c), top_rows AS (SELECT src, entry_id, updated_at, hits, score FROM scored ORDER BY score DESC, hits DESC, updated_at DESC, entry_id DESC LIMIT #{p_lim}), relevant_all AS (SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at, t.inserted_at, t.updated_at, r.hits, r.score FROM top_rows r JOIN triage_context_entries t ON r.src = 'p' AND t.project_id = $1 AND t.entry_id = r.entry_id UNION ALL SELECT c.entry_id, c.kind, c.state, c.payload, NULL::timestamptz AS next_check_at, c.resolved_at, c.inserted_at, c.updated_at, r.hits, r.score FROM top_rows r JOIN triage_channel_context_entries c ON r.src = 'c' AND c.project_id = $1 AND c.entry_id = r.entry_id)"
end
