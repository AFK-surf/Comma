defmodule SalixStore.TriageProductRuntime do
  @moduledoc """
  PostgreSQL store for shared project context entries
  (`triage_context_entries`) used by group triage
  (`SalixIM.GroupTriage.Knowledge`) and project Knowledge.
  """

  alias SalixStore.{Crypto, Repo}

  @max_recent 100
  @max_group_triage_candidates 3
  @max_context_subject_chars 160
  @max_context_value_chars 2_000
  @max_seconds_epoch 10_000_000_000
  @max_millis_epoch 100_000_000_000_000
  @max_micros_epoch 100_000_000_000_000_000

  @doc """
  Records durable `project_fact` and `decision` context candidates learned by
  group triage (`SalixIM.GroupTriage`) into `triage_context_entries`.

  Only what takes effect is kept: `inferred` / `unattributed` candidates return
  `not_retained` before any duplicate or reinforcement check; `explicit`
  candidates with no active entry on that `subject_key` activate automatically;
  matching active entries reinforce only when persisted evidence changes
  (zero-UPDATE idempotent replay without mutating values, `updated_at`, or
  original provenance); conflicting `explicit` values atomically supersede
  (`proposed` -> `superseded` -> `active`) only when both the active entry and
  incoming candidate carry complete verified explicit timestamps and the
  incoming timestamp is strictly newer; all other conflicts
  (missing/incomplete/older/same-timestamp) and replays of superseded/resolved
  entries return `stale_ignored`.
  """
  @spec record_group_triage_context(String.t(), String.t(), String.t(), [map()]) ::
          {:ok, map()} | {:error, :invalid | :unavailable}
  def record_group_triage_context(project_id, agent_id, batch_id, candidates)
      when is_binary(project_id) and is_binary(agent_id) and is_binary(batch_id) and
             is_list(candidates) do
    cond do
      not (nonempty?(project_id) and nonempty?(agent_id) and nonempty?(batch_id)) ->
        {:error, :invalid}

      candidates == [] ->
        {:ok, %{"candidate_count" => 0, "active_count" => 0, "entries" => []}}

      length(candidates) > @max_group_triage_candidates or
          not Enum.all?(candidates, &valid_group_triage_candidate?/1) ->
        {:error, :invalid}

      true ->
        obligation_id = "group-triage:" <> batch_id

        prepared =
          candidates
          |> Enum.with_index()
          |> Enum.map(fn {candidate, idx} ->
            prepare_context_candidate(project_id, candidate, idx)
          end)

        Repo.transaction(fn ->
          # Acquire transaction-scoped advisory locks in a global deterministic
          # order so concurrent inserts and corrections serialize without
          # deadlocks under PostgreSQL READ COMMITTED.
          prepared
          |> Enum.map(&{&1.kind, &1.subject_key})
          |> Enum.uniq()
          |> Enum.sort()
          |> Enum.each(fn {kind, subject_key} ->
            lock_subject_xact!(project_id, kind, subject_key)
          end)

          entries =
            prepared
            |> Enum.map(fn item ->
              res = apply_context_candidate(project_id, agent_id, obligation_id, item)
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
          {:error, _reason} -> {:error, :unavailable}
        end
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def record_group_triage_context(_project_id, _agent_id, _batch_id, _candidates),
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

    if Keyword.keys(opts) -- [:limit, :query, :entry_ids, :kinds, :knowledge_scopes] == [] and
         nonempty?(project_id) and
         is_list(entry_ids) and length(entry_ids) <= 20 and
         Enum.all?(entry_ids, &(nonempty?(&1) and byte_size(&1) <= 256)) and
         valid_context_filter?(kinds, ~w(project_fact decision follow_up)) and
         valid_context_filter?(knowledge_scopes, ~w(project person unattributed)) and
         (is_nil(query) or (is_binary(query) and byte_size(query) <= 2_048)) and
         is_integer(limit) and limit in 1..@max_recent do
      with {:ok, pinned} <- read_pinned_context(project_id, entry_ids, kinds, knowledge_scopes),
           {:ok, relevant} <-
             read_active_context(project_id, limit, query, kinds, knowledge_scopes) do
        {:ok, (pinned ++ relevant) |> Enum.uniq_by(& &1.entry_id) |> Enum.take(limit)}
      end
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  end

  def list_active_context(_project_id, _opts), do: {:error, :invalid}

  defp valid_group_triage_candidate?(
         %{
           "kind" => kind,
           "subject" => subject,
           "value" => value,
           "confidence" => confidence,
           "source_refs" => source_refs
         } = candidate
       )
       when kind in ["project_fact", "decision"] and confidence in ["explicit", "inferred"] and
              is_binary(subject) and is_binary(value) and is_list(source_refs) and
              source_refs != [] do
    trimmed_subject = String.trim(subject)
    trimmed_value = String.trim(value)

    trimmed_subject != "" and
      String.length(trimmed_subject) <= @max_context_subject_chars and
      trimmed_value != "" and
      String.length(trimmed_value) <= @max_context_value_chars and
      length(source_refs) <= 10 and
      length(source_refs) == length(Enum.uniq(source_refs)) and
      Enum.all?(source_refs, &(is_binary(&1) and nonempty?(&1) and byte_size(&1) <= 512)) and
      valid_source_attribution?(candidate["source_attribution"], source_refs) and
      candidate["knowledge_scope"] in [nil, "project", "unattributed"]
  end

  defp valid_group_triage_candidate?(_candidate), do: false

  defp prepare_context_candidate(project_id, candidate, idx) do
    scope =
      if candidate["knowledge_scope"] == "unattributed", do: "unattributed", else: "project"

    normalized =
      candidate
      |> Map.take(~w(kind subject value confidence source_refs source_attribution))
      |> Map.put("knowledge_scope", scope)
      |> Map.put("scope_owner", %{"kind" => scope, "id" => project_id})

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

    %{
      idx: idx,
      candidate: normalized,
      kind: kind,
      subject_key: subject_key,
      value_key: value_key,
      evidence_key: evidence_key,
      entry_id: entry_id,
      source_refs: source_refs,
      evidence_bounds: extract_evidence_timestamp_bounds(normalized)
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

  defp read_pinned_context(_project_id, [], _kinds, _scopes), do: {:ok, []}

  defp read_pinned_context(project_id, entry_ids, kinds, scopes) do
    case Repo.query(
           """
           SELECT entry_id, kind, state, payload, next_check_at, resolved_at,
                  extract(epoch FROM inserted_at) * 1000,
                  extract(epoch FROM updated_at) * 1000
           FROM triage_context_entries
           WHERE project_id = $1 AND state = 'active' AND entry_id = ANY($2::text[])
             AND ($3::text[] IS NULL OR kind = ANY($3::text[]))
             AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[]))
           ORDER BY entry_id
           """,
           [project_id, entry_ids, kinds, scopes]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &context_row/1)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp read_active_context(project_id, limit, nil, kinds, scopes) do
    case Repo.query(
           """
           SELECT entry_id, kind, state, payload, next_check_at, resolved_at,
                  extract(epoch FROM inserted_at) * 1000,
                  extract(epoch FROM updated_at) * 1000
           FROM triage_context_entries
           WHERE project_id = $1
             AND state = 'active'
             AND ($3::text[] IS NULL OR kind = ANY($3::text[]))
             AND ($4::text[] IS NULL OR payload->>'knowledge_scope' = ANY($4::text[]))
           ORDER BY updated_at DESC, entry_id DESC
           LIMIT $2
           """,
           [project_id, limit, kinds, scopes]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &context_row/1)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  # The query keeps at most 24 ASCII words and 24 non-ASCII bigrams, each in
  # the order they first occur in the question. `triage_context_search_terms`
  # sorts its terms, so a plain slice would let ASCII words crowd out every CJK
  # bigram. The selected terms go to the entry query as one array parameter,
  # so the planner estimates `&&` against the GIN index on `search_terms`. An
  # entry then needs at least two matching terms, or one when the query has
  # only one.
  defp read_active_context(project_id, limit, query, kinds, scopes) do
    with {:ok, terms} <- query_terms(query) do
      read_matching_context(project_id, limit, terms, kinds, scopes)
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
           WHERE rank <= 24
           """,
           [query]
         ) do
      {:ok, %{rows: [[terms]]}} -> {:ok, terms}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp read_matching_context(_project_id, _limit, [], _kinds, _scopes), do: {:ok, []}

  defp read_matching_context(project_id, limit, terms, kinds, scopes) do
    case Repo.query(
           """
           SELECT entry_id, kind, state, payload, next_check_at, resolved_at,
                  extract(epoch FROM inserted_at) * 1000,
                  extract(epoch FROM updated_at) * 1000
           FROM triage_context_entries,
                LATERAL (
                  SELECT count(*) AS hits FROM unnest($3::text[]) AS term
                  WHERE term = ANY(search_terms)
                ) AS matched
           WHERE project_id = $1 AND state = 'active' AND search_terms && $3::text[]
             AND matched.hits >= LEAST(2, cardinality($3::text[]))
             AND ($4::text[] IS NULL OR kind = ANY($4::text[]))
             AND ($5::text[] IS NULL OR payload->>'knowledge_scope' = ANY($5::text[]))
           ORDER BY matched.hits DESC, updated_at DESC, entry_id DESC
           LIMIT $2
           """,
           [project_id, limit, terms, kinds, scopes]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &context_row/1)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp lock_subject_xact!(project_id, kind, subject_key) do
    {k1, k2} =
      advisory_lock_keys([
        "triage-subject-v1",
        <<0>>,
        project_id,
        <<0>>,
        kind,
        <<0>>,
        subject_key
      ])

    Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [k1, k2])
    :ok
  end

  defp advisory_lock_keys(iodata) do
    <<k1::signed-big-32, k2::signed-big-32, _rest::binary>> = :crypto.hash(:sha256, iodata)
    {k1, k2}
  end

  defp apply_context_candidate(project_id, agent_id, obligation_id, item, retries \\ 1) do
    %{
      candidate: candidate,
      kind: kind,
      subject_key: subject_key,
      value_key: value_key,
      evidence_key: evidence_key,
      entry_id: entry_id,
      source_refs: source_refs,
      evidence_bounds: evidence_bounds
    } = item

    evidence_ts =
      case evidence_bounds do
        {:ok, %{max_ms: max_ms, complete?: true}} -> {:ok, max_ms}
        _ -> :none
      end

    if candidate["confidence"] != "explicit" or candidate["knowledge_scope"] == "unattributed" do
      %{"state" => "ignored", "disposition" => "not_retained"}
    else
      active = lock_active_context!(project_id, kind, subject_key)
      exact = lock_exact_context!(project_id, kind, subject_key, value_key, evidence_key)

      cond do
        exact != nil ->
          if exact.state == "active" do
            %{"entry_id" => exact.entry_id, "state" => "active", "disposition" => "duplicate"}
          else
            %{
              "entry_id" => exact.entry_id,
              "state" => "ignored",
              "disposition" => "stale_ignored"
            }
          end

        active != nil and active.value_key == value_key ->
          case reinforce_context(active, source_refs, obligation_id, candidate, evidence_ts) do
            :retry when retries > 0 ->
              apply_context_candidate(project_id, agent_id, obligation_id, item, retries - 1)

            :retry ->
              Repo.rollback(:unavailable)

            result ->
              result
          end

        active != nil ->
          case handle_conflicting_candidate(
                 active,
                 entry_id,
                 project_id,
                 agent_id,
                 kind,
                 subject_key,
                 value_key,
                 evidence_key,
                 candidate,
                 source_refs,
                 obligation_id,
                 evidence_ts
               ) do
            :retry when retries > 0 ->
              apply_context_candidate(project_id, agent_id, obligation_id, item, retries - 1)

            :retry ->
              Repo.rollback(:unavailable)

            result ->
              result
          end

        true ->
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
            evidence_ts
          )
      end
    end
  end

  defp can_supersede?(active, evidence_ts) do
    case {evidence_ts, active_evidence_watermark(active)} do
      {{:ok, in_ms}, {:ok, act_ms}} -> in_ms > act_ms
      _ -> false
    end
  end

  defp handle_conflicting_candidate(
         active,
         entry_id,
         project_id,
         agent_id,
         kind,
         subject_key,
         value_key,
         evidence_key,
         candidate,
         source_refs,
         obligation_id,
         evidence_ts
       ) do
    if can_supersede?(active, evidence_ts) do
      case lock_active_for_update!(active.entry_id) do
        nil ->
          :retry

        fresh ->
          if can_supersede?(fresh, evidence_ts) do
            supersede_context_entry(
              fresh,
              entry_id,
              project_id,
              agent_id,
              kind,
              subject_key,
              value_key,
              evidence_key,
              candidate,
              source_refs,
              obligation_id,
              evidence_ts
            )
          else
            %{
              "entry_id" => fresh.entry_id,
              "state" => "ignored",
              "disposition" => "stale_ignored"
            }
          end
      end
    else
      %{"entry_id" => active.entry_id, "state" => "ignored", "disposition" => "stale_ignored"}
    end
  end

  defp supersede_context_entry(
         active,
         entry_id,
         project_id,
         agent_id,
         kind,
         subject_key,
         value_key,
         evidence_key,
         candidate,
         source_refs,
         obligation_id,
         evidence_ts
       ) do
    payload =
      build_entry_payload(entry_id, obligation_id, kind, candidate, source_refs, evidence_ts)

    case Repo.query(
           """
           INSERT INTO triage_context_entries
             (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
              state, payload, next_check_at)
           VALUES ($1, $2, $3, $4, $5, $6, $7, 'proposed', $8, NULL)
           ON CONFLICT (project_id, kind, subject_key, value_key, evidence_key) DO NOTHING
           RETURNING entry_id
           """,
           [
             entry_id,
             project_id,
             agent_id,
             kind,
             subject_key,
             value_key,
             evidence_key,
             payload
           ]
         ) do
      {:ok, %{rows: [[new_id]]}} ->
        Repo.query!(
          """
          UPDATE triage_context_entries
          SET state = 'superseded',
              superseded_by = $2,
              updated_at = statement_timestamp()
          WHERE entry_id = $1 AND state = 'active'
          """,
          [active.entry_id, new_id]
        )

        Repo.query!(
          """
          UPDATE triage_context_entries
          SET state = 'active',
              updated_at = statement_timestamp()
          WHERE entry_id = $1
          """,
          [new_id]
        )

        %{
          "entry_id" => new_id,
          "state" => "active",
          "disposition" => "superseded",
          "superseded_entry_id" => active.entry_id
        }

      {:ok, %{rows: []}} ->
        %{"entry_id" => entry_id, "state" => "ignored", "disposition" => "stale_ignored"}

      {:error, _reason} ->
        Repo.rollback(:unavailable)
    end
  end

  defp lock_active_context!(project_id, kind, subject_key) do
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

  defp lock_exact_context!(project_id, kind, subject_key, value_key, evidence_key) do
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

  defp lock_active_for_update!(entry_id) do
    case Repo.query(
           """
           SELECT entry_id, value_key, payload
           FROM triage_context_entries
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

  defp reinforce_context(active, source_refs, obligation_id, candidate, evidence_ts) do
    case compute_reinforce_payload(active, source_refs, obligation_id, candidate, evidence_ts) do
      :noop ->
        %{"entry_id" => active.entry_id, "state" => "active", "disposition" => "duplicate"}

      {:update, _initial_payload} ->
        case lock_active_for_update!(active.entry_id) do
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
                  "UPDATE triage_context_entries SET payload = $2 WHERE entry_id = $1 AND state = 'active'",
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

  defp parse_message_ts_ms(n) when is_integer(n) and n >= 0 do
    cond do
      n < @max_seconds_epoch -> {:ok, n * 1000}
      n < @max_millis_epoch -> {:ok, n}
      n < @max_micros_epoch -> {:ok, div(n, 1000)}
      true -> :error
    end
  end

  defp parse_message_ts_ms(f) when is_float(f) and f >= 0.0 and f < 10_000_000_000.0 do
    {:ok, trunc(f * 1000)}
  end

  defp parse_message_ts_ms(raw) when is_binary(raw) do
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

  defp parse_message_ts_ms(_other), do: :error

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
      |> Map.merge(Map.take(candidate, ~w(knowledge_scope scope_owner)))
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
         evidence_ts
       ) do
    payload =
      build_entry_payload(entry_id, obligation_id, kind, candidate, source_refs, evidence_ts)

    params = [
      entry_id,
      project_id,
      agent_id,
      kind,
      subject_key,
      value_key,
      evidence_key,
      state,
      payload
    ]

    case Repo.query(
           """
           INSERT INTO triage_context_entries
             (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
              state, payload, next_check_at)
           VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, NULL)
           ON CONFLICT (project_id, kind, subject_key, value_key, evidence_key) DO NOTHING
           RETURNING entry_id, state
           """,
           params
         ) do
      {:ok, %{rows: [[stored_id, stored_state]]}} ->
        %{"entry_id" => stored_id, "state" => stored_state, "disposition" => "created"}

      {:ok, %{rows: []}} ->
        case Repo.query(
               """
               SELECT entry_id, state
               FROM triage_context_entries
               WHERE project_id = $1 AND kind = $2 AND subject_key = $3
                 AND value_key = $4 AND evidence_key = $5
               """,
               [project_id, kind, subject_key, value_key, evidence_key]
             ) do
          {:ok, %{rows: [[stored_id, "active"]]}} ->
            %{
              "entry_id" => stored_id,
              "state" => "active",
              "disposition" => "duplicate"
            }

          {:ok, %{rows: [[stored_id, _other_state]]}} ->
            %{
              "entry_id" => stored_id,
              "state" => "ignored",
              "disposition" => "stale_ignored"
            }

          _other ->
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
