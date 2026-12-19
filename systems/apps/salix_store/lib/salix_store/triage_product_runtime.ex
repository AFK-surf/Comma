defmodule SalixStore.TriageProductRuntime do
  @moduledoc """
  PostgreSQL store for shared project context entries
  (`triage_context_entries`) and dedicated channel-scoped entries
  (`triage_channel_context_entries`) used by group triage
  (`SalixIM.GroupTriage.Knowledge`) and project Knowledge.
  """

  alias SalixStore.{Crypto, Repo}

  @channel_context_table_marker "channel_context_table_v1"
  @ctx_cols "entry_id, kind, state, payload, next_check_at, resolved_at, extract(epoch FROM inserted_at) * 1000, extract(epoch FROM updated_at) * 1000"
  @raw_cols "entry_id, kind, state, payload, next_check_at, resolved_at, inserted_at, updated_at"
  @max_recent 100
  @max_group_triage_candidates 3
  @max_context_subject_chars 160
  @max_context_value_chars 2_000
  @max_seconds_epoch 10_000_000_000
  @max_millis_epoch 100_000_000_000_000
  @max_micros_epoch 100_000_000_000_000_000

  @doc "Whether dedicated-table channel writes are permitted by `channel_context_table_v1`."
  @spec channel_context_writes_enabled?() :: boolean()
  def channel_context_writes_enabled? do
    channel_marker_ok?(query_channel_marker(""))
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp query_channel_marker(lock_sql),
    do:
      Repo.query("SELECT evidence FROM salix_cutover_markers WHERE name = $1#{lock_sql}", [
        @channel_context_table_marker
      ])

  defp channel_marker_ok?({:ok, %{rows: [[%{} = ev]]}}) do
    ev["phase"] == "complete" and ev["failed"] === 0 and ev["backfill_complete"] === true and
      ev["families_completed"] == ["lark_suite", "slack"] and
      Map.get(ev, "manual_pause", false) === false and
      Map.get(ev, "requires_rescan", false) === false
  end

  defp channel_marker_ok?(_), do: false

  defp lock_channel_write_marker_for_share! do
    case query_channel_marker(" FOR SHARE") do
      {:error, _} -> {:error, :unavailable}
      res -> if channel_marker_ok?(res), do: :ok, else: {:error, :channel_writes_disabled}
    end
  end

  @doc """
  Records durable `project_fact` and `decision` context candidates learned by
  group triage (`SalixIM.GroupTriage`) or `knowledge.record` into
  `triage_context_entries` (non-channel) or `triage_channel_context_entries`
  (when `channel:` is supplied).

  Only what takes effect is kept: `inferred` / `unattributed` candidates return
  `not_retained` before any duplicate or reinforcement check; `explicit`
  candidates with no active entry on that `subject_key` activate automatically;
  matching active entries reinforce only when persisted evidence changes
  (zero-UPDATE idempotent replay without mutating values, `updated_at`, or
  original provenance); conflicting `explicit` values atomically supersede
  (`proposed` -> `superseded` -> `active`) only when both the active entry and
  incoming candidate carry complete verified explicit timestamps and the
  incoming timestamp is strictly newer; when `channel` is `nil`, passing
  `supersedes_entry_id` also atomically supersedes an active `project`-scoped
  `project_fact` / `decision` entry in the same `project_id` across subjects or
  kinds (and unlocks legacy unwatermarked rows) while enforcing strict verified
  watermark monotonicity; all other conflicts (missing/out-of-scope target,
  missing/incomplete/older/same-timestamp) and replays of superseded/resolved
  entries return `stale_ignored`.
  """
  @spec record_group_triage_context(String.t(), String.t(), String.t(), [map()], keyword()) ::
          {:ok, map()}
          | {:error, :invalid | :authority_stale | :channel_writes_disabled | :unavailable}
  def record_group_triage_context(project_id, agent_id, batch_id, candidates, opts \\ [])

  def record_group_triage_context(project_id, agent_id, batch_id, candidates, opts)
      when is_binary(project_id) and is_binary(agent_id) and is_binary(batch_id) and
             is_list(candidates) and is_list(opts) do
    channel = Keyword.get(opts, :channel)

    cond do
      Keyword.keys(opts) -- [:channel] != [] ->
        {:error, :invalid}

      not (nonempty?(project_id) and nonempty?(agent_id) and nonempty?(batch_id)) ->
        {:error, :invalid}

      not valid_channel_opt?(channel) ->
        {:error, :invalid}

      candidates == [] ->
        {:ok, %{"candidate_count" => 0, "active_count" => 0, "entries" => []}}

      length(candidates) > @max_group_triage_candidates or
          not Enum.all?(candidates, &valid_group_triage_candidate?(&1, channel)) ->
        {:error, :invalid}

      is_map(channel) and not channel_context_writes_enabled?() ->
        {:error, :channel_writes_disabled}

      true ->
        obligation_id = "group-triage:" <> batch_id

        prepared =
          candidates
          |> Enum.with_index()
          |> Enum.map(fn {candidate, idx} ->
            prepare_context_candidate(project_id, candidate, idx, channel)
          end)

        Repo.transaction(fn ->
          min_evidence_at_ms =
            case channel do
              nil ->
                nil

              %{} = ch ->
                with :ok <- lock_channel_write_marker_for_share!(),
                     {:ok, min_ms} <- verify_channel_write_authority!(project_id, ch) do
                  min_ms
                else
                  {:error, reason} -> Repo.rollback(reason)
                end
            end

          # Acquire transaction-scoped advisory locks in a global deterministic
          # order (including cross-subject/kind supersede targets) so concurrent
          # inserts and corrections serialize without deadlocks under PostgreSQL
          # READ COMMITTED.
          target_subjects =
            if is_nil(channel),
              do: lookup_supersede_lock_subjects!(project_id, prepared),
              else: []

          (Enum.map(prepared, &{&1.kind, &1.subject_key}) ++ target_subjects)
          |> Enum.uniq()
          |> Enum.sort()
          |> Enum.each(fn {kind, subject_key} ->
            lock_subject_xact!(project_id, kind, subject_key, channel)
          end)

          entries =
            prepared
            |> Enum.map(fn item ->
              res =
                apply_context_candidate(
                  project_id,
                  agent_id,
                  obligation_id,
                  item,
                  channel,
                  min_evidence_at_ms
                )

              {item.idx, res}
            end)
            |> Enum.sort_by(&elem(&1, 0))
            |> Enum.map(&elem(&1, 1))

          %{
            "candidate_count" => length(entries),
            "active_count" => Enum.count(entries, &(&1["state"] == "active")),
            "entries" => entries
          }
        end)
        |> case do
          {:ok, summary} -> {:ok, summary}
          {:error, :channel_writes_disabled} -> {:error, :channel_writes_disabled}
          {:error, :authority_stale} -> {:error, :authority_stale}
          {:error, _reason} -> {:error, :unavailable}
        end
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def record_group_triage_context(_project_id, _agent_id, _batch_id, _candidates, _opts),
    do: {:error, :invalid}

  @doc "Returns bounded context entries for one project."
  @spec list_context(String.t(), keyword()) ::
          {:ok, [map()]} | {:error, :invalid | :unavailable}
  def list_context(project_id, opts \\ [])

  def list_context(project_id, opts) when is_binary(project_id) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 50)
    agent_id = Keyword.get(opts, :agent_id)
    entry_id = Keyword.get(opts, :entry_id)
    kind = Keyword.get(opts, :kind)

    if Keyword.keys(opts) -- [:limit, :agent_id, :entry_id, :kind] == [] and nonempty?(project_id) and
         (is_nil(agent_id) or nonempty?(agent_id)) and
         (is_nil(entry_id) or nonempty?(entry_id)) and
         kind in [nil, "follow_up", "decision", "project_fact"] and is_integer(limit) and
         limit in 1..@max_recent do
      case Repo.query(
             """
             SELECT entry_id, kind, state, payload, next_check_at, resolved_at,
                    extract(epoch FROM inserted_at) * 1000,
                    extract(epoch FROM updated_at) * 1000
             FROM triage_context_entries
             WHERE project_id = $1
               AND ($3::text IS NULL OR agent_id = $3)
               AND ($4::text IS NULL OR entry_id = $4)
               AND ($5::text IS NULL OR kind = $5)
             ORDER BY updated_at DESC, entry_id DESC
             LIMIT $2
             """,
             [project_id, limit, agent_id, entry_id, kind]
           ) do
        {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &context_row/1)}
        {:error, _reason} -> {:error, :unavailable}
      end
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  end

  def list_context(_project_id, _opts), do: {:error, :invalid}

  @doc "Returns bounded active context entries for one project."
  @spec list_active_context(String.t(), keyword()) ::
          {:ok, [map()]} | {:error, :invalid | :unavailable}
  def list_active_context(project_id, opts \\ [])

  def list_active_context(project_id, opts)
      when is_binary(project_id) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 50)
    query = Keyword.get(opts, :query)
    entry_ids = Keyword.get(opts, :entry_ids, [])
    kinds = Keyword.get(opts, :kinds)
    knowledge_scopes = Keyword.get(opts, :knowledge_scopes)
    channel = Keyword.get(opts, :channel)

    if Keyword.keys(opts) -- [:limit, :query, :entry_ids, :kinds, :knowledge_scopes, :channel] ==
         [] and
         nonempty?(project_id) and
         valid_channel_opt?(channel) and
         is_list(entry_ids) and length(entry_ids) <= 20 and
         Enum.all?(entry_ids, &(nonempty?(&1) and byte_size(&1) <= 256)) and
         valid_context_filter?(kinds, ~w(project_fact decision follow_up)) and
         valid_context_filter?(knowledge_scopes, ~w(project channel person unattributed)) and
         (is_nil(query) or (is_binary(query) and byte_size(query) <= 2_048)) and
         is_integer(limit) and limit in 1..@max_recent do
      case channel do
        %{} = ch ->
          read_channel_active_context(
            project_id,
            limit,
            query,
            entry_ids,
            kinds,
            knowledge_scopes,
            ch
          )

        nil ->
          with {:ok, pinned} <-
                 read_pinned_context(
                   project_id,
                   entry_ids,
                   kinds,
                   knowledge_scopes,
                   nil
                 ),
               {:ok, relevant} <-
                 read_active_context(
                   project_id,
                   limit,
                   query,
                   kinds,
                   knowledge_scopes,
                   nil
                 ) do
            {:ok, (pinned ++ relevant) |> Enum.uniq_by(& &1.entry_id) |> Enum.take(limit)}
          end
      end
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  end

  def list_active_context(_project_id, _opts), do: {:error, :invalid}

  defp valid_channel_opt?(nil), do: true

  defp valid_channel_opt?(%{
         tenant_id: tenant_id,
         provider: provider,
         connect_id: connect_id,
         chat_id: chat_id,
         channel_key: channel_key,
         authority_generation: gen
       })
       when provider in ~w(feishu lark telegram slack) and is_integer(gen) and gen > 0 do
    nonempty?(tenant_id) and nonempty?(connect_id) and nonempty?(chat_id) and
      channel_key == "#{provider}:#{chat_id}"
  end

  defp valid_channel_opt?(_other), do: false

  defp channel_tables("slack"), do: {"slack_group_triage_sources", "slack_group_triage_chats"}
  defp channel_tables(_provider), do: {"lark_suite_triage_sources", "lark_suite_triage_chats"}

  # High-frequency runtime commit guard: does NOT take the admin advisory lock.
  # Locks strictly top-down: sources FOR SHARE -> chats FOR SHARE.
  defp verify_channel_write_authority!(project_id, channel) do
    {sources_table, chats_table} = channel_tables(channel.provider)

    with {:ok, %{rows: [[true, nil]]}} <-
           Repo.query(
             """
             SELECT enabled, retired_at
             FROM #{sources_table}
             WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3
             FOR SHARE
             """,
             [channel.tenant_id, channel.provider, channel.connect_id]
           ),
         {:ok, %{rows: [[true, ^project_id, gen, min_ms]]}}
         when is_integer(gen) and gen > 0 and gen == channel.authority_generation and
                is_integer(min_ms) <-
           Repo.query(
             """
             SELECT enabled, knowledge_project_id, authority_generation, min_evidence_at_ms
             FROM #{chats_table}
             WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4
             FOR SHARE
             """,
             [channel.tenant_id, channel.provider, channel.connect_id, channel.chat_id]
           ) do
      {:ok, min_ms}
    else
      {:error, _reason} -> {:error, :unavailable}
      _stale -> {:error, :authority_stale}
    end
  end

  defp channel_key_parts(ch),
    do: [ch.tenant_id, ch.provider, ch.connect_id, ch.chat_id, "#{ch.authority_generation}"]

  defp ch_scope(ch, pid),
    do: [ch.tenant_id, pid, ch.provider, ch.connect_id, ch.chat_id, ch.authority_generation]

  defp read_channel_active_context(pid, lim, nil, [], k, s, ch),
    do: run_ctx_query(active_context_query(pid, lim, k, s, ch))

  defp read_channel_active_context(pid, lim, nil, ids, k, s, ch),
    do: run_ctx_query(combined_active_context_query(pid, lim, ids, k, s, ch), lim)

  defp read_channel_active_context(pid, lim, query, ids, k, s, ch) do
    with {:ok, terms} <- query_terms(query) do
      cond do
        terms == [] and ids == [] ->
          {:ok, []}

        terms == [] ->
          run_ctx_query(pinned_context_query(pid, ids, k, s, ch), lim)

        ids == [] ->
          run_ctx_query(matching_context_query(pid, lim, terms, k, s, ch))

        true ->
          run_ctx_query(combined_matching_context_query(pid, lim, terms, ids, k, s, ch), lim)
      end
    end
  end

  defp run_ctx_query({sql, params}, take \\ nil) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        list = Enum.map(rows, &context_row/1)
        {:ok, if(take, do: list |> Enum.uniq_by(& &1.entry_id) |> Enum.take(take), else: list)}

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  defp valid_group_triage_candidate?(
         %{
           "kind" => kind,
           "subject" => subject,
           "value" => value,
           "confidence" => confidence,
           "source_refs" => source_refs
         } = candidate,
         channel
       )
       when kind in ["project_fact", "decision"] and confidence in ["explicit", "inferred"] and
              is_binary(subject) and is_binary(value) and is_list(source_refs) and
              source_refs != [] do
    trimmed_subject = String.trim(subject)
    trimmed_value = String.trim(value)

    allowed_scopes =
      if is_nil(channel),
        do: [nil, "project", "unattributed"],
        else: [nil, "channel", "project", "unattributed"]

    trimmed_subject != "" and
      String.length(trimmed_subject) <= @max_context_subject_chars and
      trimmed_value != "" and
      String.length(trimmed_value) <= @max_context_value_chars and
      length(source_refs) <= 10 and
      length(source_refs) == length(Enum.uniq(source_refs)) and
      Enum.all?(source_refs, &(is_binary(&1) and nonempty?(&1) and byte_size(&1) <= 512)) and
      valid_source_attribution?(candidate["source_attribution"], source_refs) and
      valid_supersedes_entry_id?(candidate["supersedes_entry_id"], channel) and
      candidate["knowledge_scope"] in allowed_scopes
  end

  defp valid_group_triage_candidate?(_candidate, _channel), do: false

  defp valid_supersedes_entry_id?(nil, _channel), do: true

  defp valid_supersedes_entry_id?(id, nil) when is_binary(id),
    do: nonempty?(id) and byte_size(id) <= 256

  defp valid_supersedes_entry_id?(_other, _channel), do: false

  defp prepare_context_candidate(project_id, candidate, idx, channel) do
    normalized =
      cond do
        candidate["knowledge_scope"] == "unattributed" ->
          candidate
          |> Map.take(~w(kind subject value confidence source_refs source_attribution))
          |> Map.put("knowledge_scope", "unattributed")
          |> Map.put("scope_owner", %{"kind" => "unattributed", "id" => project_id})

        is_map(channel) ->
          candidate
          |> Map.take(~w(kind subject value confidence source_refs source_attribution))
          |> Map.put("knowledge_scope", "channel")
          |> Map.put("visibility", "channel")
          |> Map.put("channel_key", channel.channel_key)
          |> Map.put("channel_id", channel.chat_id)
          |> Map.put("connect_id", channel.connect_id)
          |> Map.put("authority_generation", channel.authority_generation)
          |> Map.put("scope_owner", %{"kind" => "channel", "id" => channel.channel_key})

        true ->
          candidate
          |> Map.take(~w(kind subject value confidence source_refs source_attribution))
          |> Map.put("knowledge_scope", "project")
          |> Map.put("scope_owner", %{"kind" => "project", "id" => project_id})
      end

    kind = normalized["kind"]
    subject = String.trim(normalized["subject"])
    value = String.trim(normalized["value"])
    source_refs = normalized["source_refs"] |> Enum.uniq() |> Enum.sort()

    subject_identity =
      if normalized["knowledge_scope"] do
        [
          normalized["knowledge_scope"],
          get_in(normalized, ["scope_owner", "id"]) || "",
          String.downcase(subject)
        ]
      else
        [String.downcase(subject)]
      end

    ch_entry? = is_map(channel) and normalized["knowledge_scope"] == "channel"

    subject_identity =
      if ch_entry?,
        do: ["channel" | channel_key_parts(channel) ++ [String.downcase(subject)]],
        else: subject_identity

    subject_key =
      Crypto.hex([
        "triage-context-subject-v1",
        <<0>>,
        kind,
        <<0>>,
        Enum.intersperse(subject_identity, <<0>>)
      ])

    value_key = Crypto.hex(["triage-context-value-v1", <<0>>, value])
    evidence_key = Crypto.hex(["triage-context-evidence-v1", <<0>>, framed(source_refs)])

    entry_id =
      "triage-context-" <>
        Crypto.hex([
          project_id,
          <<0>>,
          kind,
          <<0>>,
          subject_key,
          <<0>>,
          value_key,
          <<0>>,
          evidence_key
        ])

    entry_id =
      if ch_entry? do
        parts =
          channel_key_parts(channel) ++ [project_id, kind, subject_key, value_key, evidence_key]

        "triage-channel-context-" <> Crypto.hex(Enum.intersperse(parts, <<0>>))
      else
        entry_id
      end

    %{
      idx: idx,
      candidate: normalized,
      kind: kind,
      subject_key: subject_key,
      value_key: value_key,
      evidence_key: evidence_key,
      entry_id: entry_id,
      source_refs: source_refs,
      evidence_bounds: extract_evidence_timestamp_bounds(normalized),
      supersedes_entry_id: candidate["supersedes_entry_id"]
    }
  end

  defp valid_source_attribution?(nil, _source_refs), do: true

  defp valid_source_attribution?(attribution, source_refs) when is_list(attribution) do
    unique_refs = Enum.uniq(source_refs)

    if length(attribution) <= 10 and length(attribution) == length(unique_refs) and
         Enum.all?(attribution, &match?(%{"source_ref" => ref} when is_binary(ref), &1)) do
      attr_refs = Enum.map(attribution, & &1["source_ref"])

      length(Enum.uniq(attr_refs)) == length(unique_refs) and
        MapSet.new(attr_refs) == MapSet.new(unique_refs)
    else
      false
    end
  end

  defp valid_source_attribution?(_other, _source_refs), do: false

  defp valid_context_filter?(nil, _allowed), do: true

  defp valid_context_filter?(values, allowed) when is_list(values) and values != [] do
    Enum.all?(values, &(&1 in allowed))
  end

  defp valid_context_filter?(_values, _allowed), do: false

  @doc false
  def pinned_context_query(pid, ids, k, s, %{} = ch) do
    tail = "SELECT #{@ctx_cols} FROM pinned_all ORDER BY entry_id ASC"
    ch_query(ch, 5, [pid, ids, k, s], pinned_union_cte("$2", "$3", "$4"), tail)
  end

  def pinned_context_query(project_id, entry_ids, kinds, scopes, channel) do
    {channel_sql, channel_params} = channel_read_filter_sql(channel, 5)

    sql = """
    SELECT entry_id, kind, state, payload, next_check_at, resolved_at,
           extract(epoch FROM inserted_at) * 1000,
           extract(epoch FROM updated_at) * 1000
    FROM triage_context_entries
    WHERE project_id = $1 AND state = 'active' AND entry_id = ANY($2::text[])
      AND ($3::text[] IS NULL OR kind = ANY($3::text[]))
      AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[]))
      #{channel_sql}
    ORDER BY entry_id
    """

    {sql, [project_id, entry_ids, kinds, scopes] ++ channel_params}
  end

  defp read_pinned_context(_project_id, [], _kinds, _scopes, _channel), do: {:ok, []}

  defp read_pinned_context(project_id, entry_ids, kinds, scopes, channel) do
    {sql, params} = pinned_context_query(project_id, entry_ids, kinds, scopes, channel)

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &context_row/1)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @doc false
  def active_context_query(pid, lim, k, s, %{} = ch) do
    tail =
      "SELECT #{@ctx_cols} FROM relevant_all ORDER BY updated_at DESC, entry_id DESC LIMIT $2"

    ch_query(ch, 5, [pid, lim, k, s], active_union_ctes("$2", "$3", "$4"), tail)
  end

  def active_context_query(project_id, limit, kinds, scopes, channel) do
    {channel_sql, channel_params} = channel_read_filter_sql(channel, 5)

    sql = """
    SELECT entry_id, kind, state, payload, next_check_at, resolved_at,
           extract(epoch FROM inserted_at) * 1000,
           extract(epoch FROM updated_at) * 1000
    FROM triage_context_entries
    WHERE project_id = $1
      AND state = 'active'
      AND ($3::text[] IS NULL OR kind = ANY($3::text[]))
      AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[]))
      #{channel_sql}
    ORDER BY updated_at DESC, entry_id DESC
    LIMIT $2
    """

    {sql, [project_id, limit, kinds, scopes] ++ channel_params}
  end

  defp read_active_context(project_id, limit, nil, kinds, scopes, channel) do
    {sql, params} = active_context_query(project_id, limit, kinds, scopes, channel)

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &context_row/1)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  # The query keeps at most 24 ASCII words and 48 non-ASCII bigrams, each in
  # the order they first occur in the question. `triage_context_search_terms`
  # sorts its terms, so a plain slice would let ASCII words crowd out every CJK
  # bigram. The selected terms go to the entry query as one array parameter,
  # so the planner estimates `&&` against the GIN index on `search_terms`. An
  # entry then needs at least two matching terms, or one when the query has
  # only one.
  defp read_active_context(project_id, limit, query, kinds, scopes, channel) do
    with {:ok, terms} <- query_terms(query) do
      read_matching_context(project_id, limit, terms, kinds, scopes, channel)
    end
  end

  defp query_terms(query) do
    case Repo.query(
           """
           SELECT coalesce(array_agg(term ORDER BY ascii, first_at, term), ARRAY[]::text[])
           FROM (
             SELECT term, ascii, first_at,
                    row_number() OVER (PARTITION BY ascii ORDER BY first_at, term) AS rank
             FROM (
               SELECT term, term ~ '^[a-z0-9_]+$' AS ascii, strpos(lower($1), term) AS first_at
               FROM unnest(triage_context_search_terms($1)) AS term
             ) AS split
           ) AS ranked
           WHERE (ascii AND rank <= 24) OR (NOT ascii AND rank <= 48)
           """,
           [query]
         ) do
      {:ok, %{rows: [[terms]]}} -> {:ok, terms}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @doc false
  def combined_active_context_query(pid, lim, ids, k, s, %{} = ch) do
    ctes = "#{pinned_union_cte("$3", "$4", "$5")}, #{active_union_ctes("$2", "$4", "$5")}"
    ch_query(ch, 6, [pid, lim, ids, k, s], ctes, combined_sql("updated_at DESC, entry_id DESC"))
  end

  @doc false
  def combined_matching_context_query(pid, lim, terms, ids, k, s, %{} = ch) do
    ctes = "#{pinned_union_cte("$4", "$5", "$6")}, #{matching_union_ctes("$2", "$3", "$5", "$6")}"
    tail = combined_sql("score DESC, hits DESC, updated_at DESC, entry_id DESC")
    ch_query(ch, 7, [pid, lim, terms, ids, k, s], ctes, tail)
  end

  @doc false
  def matching_context_query(pid, lim, terms, k, s, %{} = ch) do
    ctes = matching_union_ctes("$2", "$3", "$4", "$5")

    tail =
      "SELECT #{@ctx_cols} FROM relevant_all ORDER BY score DESC, hits DESC, updated_at DESC, entry_id DESC LIMIT $2"

    ch_query(ch, 6, [pid, lim, terms, k, s], ctes, tail)
  end

  def matching_context_query(project_id, limit, terms, kinds, scopes, channel) do
    {channel_sql, channel_params} = channel_read_filter_sql(channel, 6)

    sql = """
    WITH candidates AS (
      SELECT entry_id, updated_at, search_terms,
             triage_context_search_terms(coalesce(payload->>'subject', '')) AS subject_terms,
             matched.hits
      FROM triage_context_entries,
           LATERAL (
             SELECT count(*) AS hits FROM unnest($3::text[]) AS term
             WHERE term = ANY(search_terms)
           ) AS matched
      WHERE project_id = $1 AND state = 'active' AND search_terms && $3::text[]
        AND matched.hits >= LEAST(2, cardinality($3::text[]))
        AND ($4::text[] IS NULL OR kind = ANY($4::text[]))
        AND ($5::text[] IS NULL OR payload->>'knowledge_scope' = ANY($5::text[]))
        #{channel_sql}
    ),
    term_df AS MATERIALIZED (
      SELECT term, count(*) AS df
      FROM candidates, LATERAL unnest($3::text[]) AS term
      WHERE term = ANY(candidates.search_terms)
      GROUP BY term
    ),
    scored AS (
      SELECT c.entry_id, c.updated_at, c.hits,
             COALESCE((
               SELECT sum(
                 (CASE WHEN t.term = ANY(c.subject_terms) THEN 2.0 ELSE 1.0 END)
                 / (1.0 + t.df)
               )
               FROM term_df t
               WHERE t.term = ANY(c.search_terms)
             ), 0.0) AS score
      FROM candidates c
    ),
    top_ids AS (
      SELECT entry_id, updated_at, hits, score
      FROM scored
      ORDER BY score DESC, hits DESC, updated_at DESC, entry_id DESC
      LIMIT $2
    )
    SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at,
           extract(epoch FROM t.inserted_at) * 1000,
           extract(epoch FROM t.updated_at) * 1000
    FROM top_ids
    JOIN triage_context_entries t ON t.project_id = $1 AND t.entry_id = top_ids.entry_id
    ORDER BY top_ids.score DESC, top_ids.hits DESC, top_ids.updated_at DESC, top_ids.entry_id DESC
    """

    {sql, [project_id, limit, terms, kinds, scopes] ++ channel_params}
  end

  defp read_matching_context(_project_id, _limit, [], _kinds, _scopes, _channel), do: {:ok, []}

  defp read_matching_context(project_id, limit, terms, kinds, scopes, channel) do
    {sql, params} = matching_context_query(project_id, limit, terms, kinds, scopes, channel)

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &context_row/1)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp channel_read_filter_sql(nil, _base_idx),
    do: {"AND COALESCE(payload->>'knowledge_scope', '') <> 'channel'", []}

  defp combined_sql(rel_order),
    do:
      "SELECT #{@ctx_cols} FROM (SELECT 1 AS bucket, row_number() OVER (ORDER BY entry_id ASC) AS rn, #{@raw_cols} FROM pinned_all UNION ALL SELECT 2 AS bucket, row_number() OVER (ORDER BY #{rel_order}) AS rn, #{@raw_cols} FROM relevant_all) merged ORDER BY bucket ASC, rn ASC"

  defp ch_query(ch, i, base, ctes, tail) do
    {auth_sql, ap} = channel_auth_cte(ch, i)
    {"WITH #{auth_sql}, #{ctes} #{tail}", base ++ ap}
  end

  defp channel_auth_cte(ch, i) do
    {s_tbl, c_tbl} = channel_tables(ch.provider)
    ap = [ch.tenant_id, ch.provider, ch.connect_id, ch.chat_id, ch.authority_generation]

    {"auth AS (SELECT s.tenant_id, s.provider, s.connect_id, c.chat_id, c.authority_generation, c.knowledge_project_id AS project_id FROM #{s_tbl} s JOIN #{c_tbl} c ON c.tenant_id = s.tenant_id AND c.provider = s.provider AND c.connect_id = s.connect_id WHERE s.tenant_id = $#{i} AND s.provider = $#{i + 1} AND s.connect_id = $#{i + 2} AND c.chat_id = $#{i + 3} AND s.enabled = true AND s.retired_at IS NULL AND c.enabled = true AND c.knowledge_project_id = $1 AND c.authority_generation = $#{i + 4} AND c.authority_generation > 0 LIMIT 1)",
     ap}
  end

  defp ch_join,
    do:
      "JOIN auth a ON c.tenant_id = a.tenant_id AND c.provider = a.provider AND c.connect_id = a.connect_id AND c.chat_id = a.chat_id AND c.authority_generation = a.authority_generation AND c.project_id = a.project_id"

  defp ch_fallback_sql,
    do:
      "AND NOT EXISTS (SELECT 1 FROM triage_context_entries t WHERE t.project_id = c.project_id AND t.state = 'active' AND t.payload->>'knowledge_scope' = 'project' AND t.kind = c.kind AND lower(btrim(COALESCE(t.payload->>'subject', ''))) = lower(btrim(COALESCE(c.payload->>'subject', ''))))"

  defp pinned_union_cte(p_ids, p_k, p_s),
    do:
      "pinned_all AS (SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at, t.inserted_at, t.updated_at FROM triage_context_entries t WHERE EXISTS (SELECT 1 FROM auth) AND t.project_id = $1 AND t.state = 'active' AND t.entry_id = ANY(#{p_ids}::text[]) AND (#{p_k}::text[] IS NULL OR t.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR t.payload->>'knowledge_scope' = ANY(#{p_s}::text[])) AND COALESCE(t.payload->>'knowledge_scope', '') <> 'channel' UNION ALL SELECT c.entry_id, c.kind, c.state, c.payload, NULL::timestamptz AS next_check_at, c.resolved_at, c.inserted_at, c.updated_at FROM triage_channel_context_entries c #{ch_join()} WHERE c.state = 'active' AND c.entry_id = ANY(#{p_ids}::text[]) AND (#{p_k}::text[] IS NULL OR c.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR 'channel' = ANY(#{p_s}::text[])) #{ch_fallback_sql()})"

  defp active_union_ctes(p_lim, p_k, p_s),
    do:
      "proj_rows AS (SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at, t.inserted_at, t.updated_at FROM triage_context_entries t WHERE EXISTS (SELECT 1 FROM auth) AND t.project_id = $1 AND t.state = 'active' AND (#{p_k}::text[] IS NULL OR t.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR t.payload->>'knowledge_scope' = ANY(#{p_s}::text[])) AND COALESCE(t.payload->>'knowledge_scope', '') <> 'channel' ORDER BY t.updated_at DESC, t.entry_id DESC LIMIT #{p_lim}), ch_rows AS (SELECT c.entry_id, c.kind, c.state, c.payload, NULL::timestamptz AS next_check_at, c.resolved_at, c.inserted_at, c.updated_at FROM triage_channel_context_entries c #{ch_join()} WHERE c.state = 'active' AND (#{p_k}::text[] IS NULL OR c.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR 'channel' = ANY(#{p_s}::text[])) #{ch_fallback_sql()} ORDER BY c.updated_at DESC, c.entry_id DESC LIMIT #{p_lim}), relevant_all AS (SELECT * FROM (SELECT * FROM proj_rows UNION ALL SELECT * FROM ch_rows) u ORDER BY updated_at DESC, entry_id DESC LIMIT #{p_lim})"

  defp matching_union_ctes(p_lim, p_t, p_k, p_s),
    do:
      "proj_cand AS (SELECT 'p'::text AS src, t.entry_id, t.updated_at, triage_context_search_terms(coalesce(t.payload->>'subject', '')) AS subject_terms, t.search_terms, matched.hits FROM triage_context_entries t, LATERAL (SELECT count(*) AS hits FROM unnest(#{p_t}::text[]) AS term WHERE term = ANY(t.search_terms)) AS matched WHERE EXISTS (SELECT 1 FROM auth) AND t.project_id = $1 AND t.state = 'active' AND t.search_terms && #{p_t}::text[] AND matched.hits >= LEAST(2, cardinality(#{p_t}::text[])) AND (#{p_k}::text[] IS NULL OR t.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR t.payload->>'knowledge_scope' = ANY(#{p_s}::text[])) AND COALESCE(t.payload->>'knowledge_scope', '') <> 'channel'), ch_cand AS (SELECT 'c'::text AS src, c.entry_id, c.updated_at, triage_context_search_terms(coalesce(c.payload->>'subject', '')) AS subject_terms, c.search_terms, matched.hits FROM triage_channel_context_entries c #{ch_join()}, LATERAL (SELECT count(*) AS hits FROM unnest(#{p_t}::text[]) AS term WHERE term = ANY(c.search_terms)) AS matched WHERE c.state = 'active' AND c.search_terms && #{p_t}::text[] AND matched.hits >= LEAST(2, cardinality(#{p_t}::text[])) AND (#{p_k}::text[] IS NULL OR c.kind = ANY(#{p_k}::text[])) AND (#{p_s}::text[] IS NULL OR 'channel' = ANY(#{p_s}::text[])) #{ch_fallback_sql()}), all_cand AS (SELECT * FROM proj_cand UNION ALL SELECT * FROM ch_cand), term_df AS MATERIALIZED (SELECT term, count(*) AS df FROM all_cand, LATERAL unnest(#{p_t}::text[]) AS term WHERE term = ANY(all_cand.search_terms) GROUP BY term), scored AS (SELECT c.src, c.entry_id, c.updated_at, c.hits, COALESCE((SELECT sum((CASE WHEN t.term = ANY(c.subject_terms) THEN 2.0 ELSE 1.0 END) / (1.0 + t.df)) FROM term_df t WHERE t.term = ANY(c.search_terms)), 0.0) AS score FROM all_cand c), top_rows AS (SELECT src, entry_id, updated_at, hits, score FROM scored ORDER BY score DESC, hits DESC, updated_at DESC, entry_id DESC LIMIT #{p_lim}), relevant_all AS (SELECT t.entry_id, t.kind, t.state, t.payload, t.next_check_at, t.resolved_at, t.inserted_at, t.updated_at, r.hits, r.score FROM top_rows r JOIN triage_context_entries t ON r.src = 'p' AND t.project_id = $1 AND t.entry_id = r.entry_id UNION ALL SELECT c.entry_id, c.kind, c.state, c.payload, NULL::timestamptz AS next_check_at, c.resolved_at, c.inserted_at, c.updated_at, r.hits, r.score FROM top_rows r JOIN triage_channel_context_entries c ON r.src = 'c' AND c.project_id = $1 AND c.entry_id = r.entry_id)"

  defp lock_subject_xact!(project_id, kind, subject_key, ch) do
    parts =
      if is_map(ch),
        do: ["triage-channel-subject-v1" | channel_key_parts(ch)],
        else: ["triage-subject-v1"]

    {k1, k2} =
      advisory_lock_keys(Enum.intersperse(parts ++ [project_id, kind, subject_key], <<0>>))

    Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [k1, k2])
    :ok
  end

  defp advisory_lock_keys(iodata) do
    <<k1::signed-big-32, k2::signed-big-32, _rest::binary>> = :crypto.hash(:sha256, iodata)
    {k1, k2}
  end

  defp apply_context_candidate(
         project_id,
         agent_id,
         obligation_id,
         item,
         channel,
         min_evidence_at_ms,
         retries \\ 1
       ) do
    %{
      candidate: candidate,
      kind: kind,
      subject_key: subject_key,
      value_key: value_key,
      evidence_key: evidence_key,
      entry_id: entry_id,
      source_refs: source_refs,
      evidence_bounds: evidence_bounds,
      supersedes_entry_id: supersedes_entry_id
    } = item

    evidence_ts =
      case evidence_bounds do
        {:ok, %{max_ms: max_ms, complete?: true}} -> {:ok, max_ms}
        _ -> :none
      end

    channel_evidence_ok? =
      case {channel, evidence_bounds} do
        {nil, _} ->
          true

        {%{} = _ch, {:ok, %{min_ms: min_ms, complete?: true}}}
        when is_integer(min_evidence_at_ms) ->
          min_ms > min_evidence_at_ms

        _ ->
          false
      end

    cond do
      candidate["confidence"] != "explicit" or candidate["knowledge_scope"] == "unattributed" ->
        %{"state" => "ignored", "disposition" => "not_retained"}

      not channel_evidence_ok? ->
        %{"state" => "ignored", "disposition" => "stale_ignored"}

      true ->
        active = lock_active_context!(project_id, kind, subject_key, channel)

        exact =
          lock_exact_context!(project_id, kind, subject_key, value_key, evidence_key, channel)

        target =
          if is_nil(channel) and is_binary(supersedes_entry_id),
            do: find_active_by_id!(project_id, supersedes_entry_id),
            else: nil

        retry_or = fn
          :retry when retries > 0 ->
            apply_context_candidate(
              project_id,
              agent_id,
              obligation_id,
              item,
              channel,
              min_evidence_at_ms,
              retries - 1
            )

          :retry ->
            Repo.rollback(:unavailable)

          result ->
            result
        end

        cond do
          exact != nil and
              (is_nil(target) or target.entry_id == exact.entry_id or exact.state != "active") ->
            if exact.state == "active",
              do: %{
                "entry_id" => exact.entry_id,
                "state" => "active",
                "disposition" => "duplicate"
              },
              else: stale_ignored(exact.entry_id)

          target != nil and active == nil ->
            case retired_slot_watermark_conflict!(project_id, kind, subject_key, evidence_ts) do
              {:stale, ref_id} ->
                stale_ignored(ref_id)

              :ok ->
                handle_conflicting_candidate(
                  target,
                  project_id,
                  agent_id,
                  obligation_id,
                  item,
                  evidence_ts,
                  nil
                )
                |> retry_or.()
            end

          target != nil and active != nil and target.entry_id != active.entry_id ->
            handle_cross_supersede_occupied(
              target,
              active,
              project_id,
              agent_id,
              obligation_id,
              item,
              evidence_ts
            )
            |> retry_or.()

          is_nil(channel) and is_binary(supersedes_entry_id) and target == nil ->
            stale_ignored(if(active != nil, do: active.entry_id, else: supersedes_entry_id))

          active != nil and active.value_key == value_key ->
            reinforce_context(
              active,
              source_refs,
              obligation_id,
              candidate,
              evidence_ts,
              channel
            )
            |> retry_or.()

          active != nil ->
            handle_conflicting_candidate(
              active,
              project_id,
              agent_id,
              obligation_id,
              item,
              evidence_ts,
              channel
            )
            |> retry_or.()

          true ->
            case if(is_nil(channel) and kind in ["project_fact", "decision"],
                   do:
                     retired_slot_watermark_conflict!(project_id, kind, subject_key, evidence_ts),
                   else: :ok
                 ) do
              {:stale, ref_id} ->
                stale_ignored(ref_id)

              :ok ->
                insert_context_entry(
                  entry_id,
                  project_id,
                  agent_id,
                  kind,
                  subject_key,
                  value_key,
                  evidence_key,
                  "active",
                  candidate,
                  source_refs,
                  obligation_id,
                  evidence_ts,
                  channel
                )
            end
        end
    end
  end

  defp stale_ignored(id),
    do: %{"entry_id" => id, "state" => "ignored", "disposition" => "stale_ignored"}

  defp can_supersede?(active, evidence_ts, supersedes_entry_id) do
    case {evidence_ts, active_evidence_watermark(active)} do
      {{:ok, in_ms}, {:ok, act_ms}} ->
        in_ms > act_ms

      {{:ok, _in_ms}, :unknown} ->
        is_binary(supersedes_entry_id) and supersedes_entry_id == active.entry_id

      _ ->
        false
    end
  end

  defp handle_conflicting_candidate(
         active,
         project_id,
         agent_id,
         obligation_id,
         item,
         evidence_ts,
         channel
       ) do
    sup = if is_nil(channel), do: item.supersedes_entry_id, else: nil

    with true <- can_supersede?(active, evidence_ts, sup),
         %{} = fresh <- lock_active_for_update!(active.entry_id, channel) || :retry do
      if can_supersede?(fresh, evidence_ts, sup),
        do:
          supersede_context_entry(
            fresh,
            project_id,
            agent_id,
            obligation_id,
            item,
            evidence_ts,
            channel
          ),
        else: stale_ignored(fresh.entry_id)
    else
      :retry -> :retry
      false -> stale_ignored(active.entry_id)
    end
  end

  defp handle_cross_supersede_occupied(
         target,
         active,
         project_id,
         agent_id,
         obligation_id,
         item,
         evidence_ts
       ) do
    sup = item.supersedes_entry_id
    same_val? = active.value_key == item.value_key

    cond do
      not can_supersede?(target, evidence_ts, sup) ->
        stale_ignored(target.entry_id)

      not same_val? and not can_supersede?(active, evidence_ts, nil) ->
        stale_ignored(active.entry_id)

      true ->
        case lock_active_pair_for_update!(target.entry_id, active.entry_id) do
          :retry ->
            :retry

          {fresh_target, fresh_active} ->
            cond do
              not can_supersede?(fresh_target, evidence_ts, sup) ->
                stale_ignored(fresh_target.entry_id)

              same_val? ->
                disp =
                  case compute_reinforce_payload(
                         fresh_active,
                         item.source_refs,
                         obligation_id,
                         item.candidate,
                         evidence_ts
                       ) do
                    :noop ->
                      "duplicate"

                    {:update, payload} ->
                      Repo.query!(
                        "UPDATE triage_context_entries SET payload = $2 WHERE entry_id = $1 AND state = 'active'",
                        [fresh_active.entry_id, payload]
                      )

                      "reinforced"
                  end

                Repo.query!(
                  "UPDATE triage_context_entries SET state = 'superseded', superseded_by = $2, updated_at = statement_timestamp() WHERE entry_id = $1 AND state = 'active'",
                  [fresh_target.entry_id, fresh_active.entry_id]
                )

                %{
                  "entry_id" => fresh_active.entry_id,
                  "state" => "active",
                  "disposition" => disp,
                  "superseded_entry_id" => fresh_target.entry_id,
                  "superseded_entry_ids" => [fresh_target.entry_id]
                }

              not can_supersede?(fresh_active, evidence_ts, nil) ->
                stale_ignored(fresh_active.entry_id)

              true ->
                supersede_context_entry(
                  [fresh_target, fresh_active],
                  project_id,
                  agent_id,
                  obligation_id,
                  item,
                  evidence_ts,
                  nil
                )
            end
        end
    end
  end

  defp supersede_context_entry(
         targets,
         project_id,
         agent_id,
         obligation_id,
         item,
         evidence_ts,
         channel
       ) do
    [primary | _] = list = List.wrap(targets)

    payload =
      build_entry_payload(
        item.entry_id,
        obligation_id,
        item.kind,
        item.candidate,
        item.source_refs,
        evidence_ts
      )

    table = context_table(channel)

    row =
      {item.entry_id, project_id, agent_id, item.kind, item.subject_key, item.value_key,
       item.evidence_key}

    case insert_row(row, "proposed", payload, channel, "entry_id") do
      {:ok, %{rows: [[new_id]]}} ->
        Repo.query!(
          "UPDATE #{table} SET state = 'superseded', superseded_by = $2, updated_at = statement_timestamp() WHERE entry_id = ANY($1::text[]) AND state = 'active'",
          [list |> Enum.map(& &1.entry_id) |> Enum.sort(), new_id]
        )

        Repo.query!(
          "UPDATE #{table} SET state = 'active', updated_at = statement_timestamp() WHERE entry_id = $1",
          [new_id]
        )

        %{
          "entry_id" => new_id,
          "state" => "active",
          "disposition" => "superseded",
          "superseded_entry_id" => primary.entry_id,
          "superseded_entry_ids" => Enum.map(list, & &1.entry_id)
        }

      {:ok, %{rows: []}} ->
        stale_ignored(item.entry_id)

      {:error, _reason} ->
        Repo.rollback(:unavailable)
    end
  end

  defp context_table(nil), do: "triage_context_entries"
  defp context_table(%{}), do: "triage_channel_context_entries"

  defp lock_active_context!(pid, kind, sk, %{} = ch) do
    f = fn [id, vk, p] -> %{entry_id: id, value_key: vk, payload: p} end

    ch_row_query!(
      "entry_id, value_key, payload",
      "AND state = 'active'",
      ch_scope(ch, pid) ++ [kind, sk],
      f
    )
  end

  defp lock_active_context!(project_id, kind, subject_key, nil) do
    case Repo.query(
           """
           SELECT entry_id, value_key, payload
           FROM triage_context_entries
           WHERE project_id = $1 AND kind = $2 AND subject_key = $3 AND state = 'active'
           """,
           [project_id, kind, subject_key]
         ) do
      {:ok, %{rows: [[entry_id, value_key, payload]]}} ->
        %{entry_id: entry_id, value_key: value_key, payload: payload}

      {:ok, %{rows: []}} ->
        nil

      {:error, _reason} ->
        Repo.rollback(:unavailable)
    end
  end

  defp lock_exact_context!(pid, kind, sk, vk, ek, %{} = ch) do
    extra = "AND value_key = $9 AND evidence_key = $10"

    ch_row_query!("entry_id, state", extra, ch_scope(ch, pid) ++ [kind, sk, vk, ek], fn [id, st] ->
      %{entry_id: id, state: st}
    end)
  end

  defp lock_exact_context!(project_id, kind, subject_key, value_key, evidence_key, nil) do
    case Repo.query(
           """
           SELECT entry_id, state
           FROM triage_context_entries
           WHERE project_id = $1 AND kind = $2 AND subject_key = $3
             AND value_key = $4 AND evidence_key = $5
           """,
           [project_id, kind, subject_key, value_key, evidence_key]
         ) do
      {:ok, %{rows: [[entry_id, state]]}} -> %{entry_id: entry_id, state: state}
      {:ok, %{rows: []}} -> nil
      {:error, _reason} -> Repo.rollback(:unavailable)
    end
  end

  defp ch_row_query!(cols, extra, params, map_fn) do
    q =
      "SELECT #{cols} FROM triage_channel_context_entries WHERE tenant_id = $1 AND project_id = $2 AND provider = $3 AND connect_id = $4 AND chat_id = $5 AND authority_generation = $6 AND kind = $7 AND subject_key = $8 #{extra}"

    case Repo.query(q, params) do
      {:ok, %{rows: [row]}} -> map_fn.(row)
      {:ok, %{rows: []}} -> nil
      {:error, _} -> Repo.rollback(:unavailable)
    end
  end

  defp lookup_supersede_lock_subjects!(project_id, prepared) do
    ids = for %{supersedes_entry_id: id} <- prepared, is_binary(id), uniq: true, do: id

    sql =
      "SELECT kind, subject_key FROM triage_context_entries WHERE project_id = $1 AND entry_id = ANY($2::text[]) AND state = 'active' AND kind IN ('project_fact', 'decision') AND payload->>'knowledge_scope' = 'project'"

    if ids == [] do
      []
    else
      case Repo.query(sql, [project_id, ids]) do
        {:ok, %{rows: rows}} -> Enum.map(rows, fn [kind, sk] -> {kind, sk} end)
        {:error, _} -> Repo.rollback(:unavailable)
      end
    end
  end

  defp find_active_by_id!(project_id, entry_id) do
    sql =
      "SELECT entry_id, value_key, payload FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 AND state = 'active' AND kind IN ('project_fact', 'decision') AND payload->>'knowledge_scope' = 'project'"

    case Repo.query(sql, [project_id, entry_id]) do
      {:ok, %{rows: [[id, vk, payload]]}} -> %{entry_id: id, value_key: vk, payload: payload}
      {:ok, %{rows: []}} -> nil
      {:error, _} -> Repo.rollback(:unavailable)
    end
  end

  defp retired_slot_watermark_conflict!(project_id, kind, subject_key, evidence_ts) do
    sql =
      "SELECT t.entry_id, t.payload, s.entry_id, s.payload FROM triage_context_entries t LEFT JOIN triage_context_entries s ON s.entry_id = t.superseded_by WHERE t.project_id = $1 AND t.kind = $2 AND t.subject_key = $3 AND t.state = 'superseded' ORDER BY t.updated_at DESC, t.entry_id DESC LIMIT 1"

    case Repo.query(sql, [project_id, kind, subject_key]) do
      {:ok, %{rows: [[t_id, t_payload, s_id, s_payload]]}} ->
        t_wm = active_evidence_watermark(%{payload: t_payload})

        s_wm =
          if is_map(s_payload),
            do: active_evidence_watermark(%{payload: s_payload}),
            else: :unknown

        case max_watermark(t_wm, s_wm) do
          {:ok, wm} ->
            if match?({:ok, in_ms} when in_ms > wm, evidence_ts),
              do: :ok,
              else: {:stale, s_id || t_id}

          :unknown ->
            :ok
        end

      {:ok, %{rows: []}} ->
        :ok

      {:error, _} ->
        Repo.rollback(:unavailable)
    end
  end

  defp max_watermark({:ok, a}, {:ok, b}), do: {:ok, max(a, b)}
  defp max_watermark({:ok, a}, :unknown), do: {:ok, a}
  defp max_watermark(:unknown, {:ok, b}), do: {:ok, b}
  defp max_watermark(:unknown, :unknown), do: :unknown

  defp lock_active_pair_for_update!(target_id, active_id) do
    sql =
      "SELECT entry_id, value_key, payload FROM triage_context_entries WHERE entry_id = ANY($1::text[]) AND state = 'active' ORDER BY entry_id FOR UPDATE"

    case Repo.query(sql, [Enum.sort([target_id, active_id])]) do
      {:ok, %{rows: rows}} when length(rows) == 2 ->
        by_id =
          Map.new(rows, fn [id, vk, p] -> {id, %{entry_id: id, value_key: vk, payload: p}} end)

        {Map.fetch!(by_id, target_id), Map.fetch!(by_id, active_id)}

      {:ok, _} ->
        :retry

      {:error, _} ->
        Repo.rollback(:unavailable)
    end
  end

  defp lock_active_for_update!(entry_id, channel) do
    case Repo.query(
           """
           SELECT entry_id, value_key, payload
           FROM #{context_table(channel)}
           WHERE entry_id = $1 AND state = 'active'
           FOR UPDATE
           """,
           [entry_id]
         ) do
      {:ok, %{rows: [[id, value_key, payload]]}} ->
        %{entry_id: id, value_key: value_key, payload: payload}

      {:ok, %{rows: []}} ->
        nil

      {:error, _reason} ->
        Repo.rollback(:unavailable)
    end
  end

  defp active_evidence_watermark(active) do
    cached =
      case active.payload["evidence_at_ms"] do
        ms when is_integer(ms) and ms >= 0 -> ms
        _ -> nil
      end

    case extract_evidence_timestamp_bounds(active.payload) do
      {:ok, %{max_ms: attr_max_ms, complete?: true}} ->
        {:ok, if(is_integer(cached), do: max(cached, attr_max_ms), else: attr_max_ms)}

      _ ->
        :unknown
    end
  end

  defp compute_reinforce_payload(active, source_refs, obligation_id, candidate, evidence_ts) do
    old_refs = active.payload["source_refs"] || []
    new_refs = source_refs |> Enum.uniq() |> Enum.reject(&(&1 in old_refs)) |> Enum.sort()
    refs = Enum.take(old_refs ++ new_refs, 20)

    next_payload =
      active.payload
      |> Map.put("source_refs", refs)
      |> merge_context_attribution(candidate)
      |> maybe_advance_evidence_ts(active, evidence_ts)

    changed? =
      next_payload["source_refs"] != old_refs or
        next_payload["source_attribution"] != active.payload["source_attribution"] or
        next_payload["evidence_at_ms"] != active.payload["evidence_at_ms"]

    if changed? do
      {:update, Map.put(next_payload, "last_obligation_id", obligation_id)}
    else
      :noop
    end
  end

  defp reinforce_context(active, source_refs, obligation_id, candidate, evidence_ts, channel) do
    case compute_reinforce_payload(active, source_refs, obligation_id, candidate, evidence_ts) do
      :noop ->
        %{"entry_id" => active.entry_id, "state" => "active", "disposition" => "duplicate"}

      {:update, _initial_payload} ->
        case lock_active_for_update!(active.entry_id, channel) do
          nil ->
            :retry

          fresh ->
            case compute_reinforce_payload(
                   fresh,
                   source_refs,
                   obligation_id,
                   candidate,
                   evidence_ts
                 ) do
              :noop ->
                %{
                  "entry_id" => fresh.entry_id,
                  "state" => "active",
                  "disposition" => "duplicate"
                }

              {:update, payload} ->
                Repo.query!(
                  "UPDATE #{context_table(channel)} SET payload = $2 WHERE entry_id = $1 AND state = 'active'",
                  [fresh.entry_id, payload]
                )

                %{
                  "entry_id" => fresh.entry_id,
                  "state" => "active",
                  "disposition" => "reinforced"
                }
            end
        end
    end
  end

  defp maybe_advance_evidence_ts(payload, active, {:ok, in_ms}) do
    cached =
      case active.payload["evidence_at_ms"] do
        ms when is_integer(ms) and ms >= 0 -> [ms]
        _ -> []
      end

    attr_max =
      case extract_evidence_timestamp_bounds(active.payload) do
        {:ok, %{max_ms: ms}} -> [ms]
        :none -> []
      end

    next_ms = Enum.max([in_ms | cached ++ attr_max])

    payload
    |> Map.put("evidence_at_ms", next_ms)
    |> Map.put("evidence_ts_explicit", true)
  end

  defp maybe_advance_evidence_ts(payload, _active, :none), do: payload

  defp attribution_ts_verified?(%{"sent_at_synthetic" => true}), do: false

  defp attribution_ts_verified?(%{"source_ref" => ref} = attr) when is_binary(ref) do
    attr["ts_verified"] == true or String.starts_with?(ref, "slack://")
  end

  defp attribution_ts_verified?(_attr), do: false

  defp extract_evidence_timestamp_bounds(container) when is_map(container) do
    attrs = container["source_attribution"] || []
    unique_refs = container["source_refs"] |> List.wrap() |> Enum.uniq()

    by_ref =
      Enum.reduce(attrs, %{}, fn
        %{"source_ref" => ref} = item, acc when is_binary(ref) ->
          Map.put_new(acc, ref, item)

        _other, acc ->
          acc
      end)

    {timestamps, attrs_complete?} =
      Enum.reduce(attrs, {[], attrs != []}, fn
        %{"message_ts" => raw} = item, {acc, ok?} ->
          if attribution_ts_verified?(item) do
            case parse_message_ts_ms(raw) do
              {:ok, ms} -> {[ms | acc], ok?}
              :error -> {acc, false}
            end
          else
            {acc, false}
          end

        _other, {acc, _ok?} ->
          {acc, false}
      end)

    refs_complete? =
      unique_refs != [] and
        length(attrs) == length(unique_refs) and
        Enum.all?(unique_refs, fn ref ->
          case Map.get(by_ref, ref) do
            %{"message_ts" => raw} = item ->
              attribution_ts_verified?(item) and match?({:ok, _}, parse_message_ts_ms(raw))

            _ ->
              false
          end
        end)

    case timestamps do
      [] ->
        :none

      list ->
        {:ok,
         %{
           min_ms: Enum.min(list),
           max_ms: Enum.max(list),
           complete?: attrs_complete? and refs_complete?
         }}
    end
  end

  @doc false
  def parse_message_ts_ms(n) when is_integer(n) and n >= 0 do
    cond do
      n < @max_seconds_epoch -> {:ok, n * 1000}
      n < @max_millis_epoch -> {:ok, n}
      n < @max_micros_epoch -> {:ok, div(n, 1000)}
      true -> :error
    end
  end

  def parse_message_ts_ms(f) when is_float(f) and f >= 0.0 and f < 10_000_000_000.0 do
    {:ok, trunc(f * 1000)}
  end

  def parse_message_ts_ms(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        :error

      match?({:ok, _, _}, DateTime.from_iso8601(trimmed)) ->
        {:ok, dt, _offset} = DateTime.from_iso8601(trimmed)
        ms = DateTime.to_unix(dt, :millisecond)
        if ms >= 0 and ms < @max_millis_epoch, do: {:ok, ms}, else: :error

      Regex.match?(~r/^\d+$/, trimmed) ->
        trimmed |> String.to_integer() |> parse_message_ts_ms()

      Regex.match?(~r/^\d{1,10}\.\d{1,9}$/, trimmed) ->
        [sec_str, frac_str] = String.split(trimmed, ".", parts: 2)
        sec = String.to_integer(sec_str)
        ms3 = frac_str |> String.pad_trailing(3, "0") |> binary_part(0, 3) |> String.to_integer()
        {:ok, sec * 1000 + ms3}

      true ->
        :error
    end
  end

  def parse_message_ts_ms(_other), do: :error

  defp build_entry_payload(entry_id, obligation_id, kind, candidate, source_refs, evidence_ts) do
    base =
      %{
        "schema" => "comma.triage-context-entry.v1",
        "entry_id" => entry_id,
        "obligation_id" => obligation_id,
        "last_obligation_id" => obligation_id,
        "kind" => kind,
        "subject" => String.trim(candidate["subject"]),
        "value" => String.trim(candidate["value"]),
        "confidence" => candidate["confidence"],
        "source_refs" => source_refs
      }
      |> Map.merge(
        Map.take(
          candidate,
          ~w(knowledge_scope scope_owner visibility channel_key channel_id connect_id authority_generation)
        )
      )
      |> merge_context_attribution(candidate)

    case evidence_ts do
      {:ok, ms} ->
        base
        |> Map.put("evidence_at_ms", ms)
        |> Map.put("evidence_ts_explicit", true)

      :none ->
        Map.put(base, "evidence_ts_explicit", false)
    end
  end

  defp merge_context_attribution(payload, candidate) do
    if candidate["source_attribution"] do
      sanitized = Enum.map(candidate["source_attribution"], &sanitize_attribution_item/1)

      attribution =
        ((payload["source_attribution"] || []) ++ sanitized)
        |> Enum.uniq_by(& &1["source_ref"])
        |> Enum.filter(&(&1["source_ref"] in payload["source_refs"]))
        |> Enum.take(20)

      Map.put(payload, "source_attribution", attribution)
    else
      payload
    end
  end

  defp sanitize_attribution_item(item) when is_map(item) do
    case Map.fetch(item, "ts_verified") do
      {:ok, true} -> item
      {:ok, _other} -> Map.delete(item, "ts_verified")
      :error -> item
    end
  end

  defp insert_row({id, pid, aid, kind, sk, vk, ek}, state, payload, nil, ret) do
    q =
      "INSERT INTO triage_context_entries (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload, next_check_at) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,NULL) ON CONFLICT (project_id, kind, subject_key, value_key, evidence_key) DO NOTHING RETURNING #{ret}"

    Repo.query(q, [id, pid, aid, kind, sk, vk, ek, state, payload])
  end

  defp insert_row({id, pid, aid, kind, sk, vk, ek}, state, payload, %{} = ch, ret) do
    {lp, sp} = if ch.provider == "slack", do: {nil, "slack"}, else: {ch.provider, nil}

    q =
      "INSERT INTO triage_channel_context_entries (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider, connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16) ON CONFLICT (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key) DO NOTHING RETURNING #{ret}"

    params = [id, ch.tenant_id, pid, aid, ch.provider, lp, sp, ch.connect_id, ch.chat_id]
    Repo.query(q, params ++ [ch.authority_generation, kind, sk, vk, ek, state, payload])
  end

  defp insert_context_entry(
         entry_id,
         project_id,
         agent_id,
         kind,
         subject_key,
         value_key,
         evidence_key,
         state,
         candidate,
         source_refs,
         obligation_id,
         evidence_ts,
         channel
       ) do
    payload =
      build_entry_payload(entry_id, obligation_id, kind, candidate, source_refs, evidence_ts)

    row = {entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key}

    case insert_row(row, state, payload, channel, "entry_id, state") do
      {:ok, %{rows: [[stored_id, stored_state]]}} ->
        %{"entry_id" => stored_id, "state" => stored_state, "disposition" => "created"}

      {:ok, %{rows: []}} ->
        case lock_exact_context!(project_id, kind, subject_key, value_key, evidence_key, channel) do
          %{entry_id: stored_id, state: "active"} ->
            %{"entry_id" => stored_id, "state" => "active", "disposition" => "duplicate"}

          %{entry_id: stored_id} ->
            %{"entry_id" => stored_id, "state" => "ignored", "disposition" => "stale_ignored"}

          nil ->
            Repo.rollback(:conflict)
        end

      {:error, _reason} ->
        Repo.rollback(:unavailable)
    end
  end

  defp context_row([
         entry_id,
         kind,
         state,
         payload,
         next_check_at,
         resolved_at,
         inserted_at,
         updated_at
       ]) do
    stopped? =
      state == "resolved" and
        payload["resolved_reason"] in ["source_authority_stale", "follow_up_expired"]

    %{
      entry_id: entry_id,
      kind: kind,
      state: if(stopped?, do: :stopped, else: state_atom(state)),
      payload: payload,
      next_check_at: if(state == "active", do: next_check_at),
      resolved_at: if(stopped?, do: nil, else: resolved_at),
      stopped_at: if(stopped?, do: resolved_at),
      inserted_at: decimal_millis(inserted_at),
      updated_at: decimal_millis(updated_at)
    }
  end

  defp framed(parts),
    do: Enum.map(parts, fn part -> [Integer.to_string(byte_size(part)), ":", part, ";"] end)

  defp state_atom(value)
       when value in [
              "pending",
              "claimed",
              "applied",
              "stale",
              "failed",
              "active",
              "proposed",
              "resolved",
              "superseded"
            ],
       do: String.to_existing_atom(value)

  defp state_atom(_value), do: :unknown
  defp decimal_millis(%Decimal{} = value), do: value |> Decimal.round(0) |> Decimal.to_integer()
  defp decimal_millis(value) when is_number(value), do: round(value)
  defp nonempty?(value), do: is_binary(value) and String.trim(value) != ""
end
