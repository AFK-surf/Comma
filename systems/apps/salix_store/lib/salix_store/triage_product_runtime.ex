defmodule SalixStore.TriageProductRuntime do
  @moduledoc """
  PostgreSQL store for shared project context entries (`triage_context_entries`)
  used by group triage (`SalixIM.GroupTriage.Knowledge`) and project Knowledge.
  """

  alias SalixStore.{Crypto, Repo}

  @max_recent 100
  @max_group_triage_candidates 3
  @max_context_subject_chars 160
  @max_context_value_chars 2_000

  @doc """
  Records durable `project_fact` and `decision` context candidates learned by
  group triage (`SalixIM.GroupTriage`) into the Swarm's shared
  `triage_context_entries` table.

  Every candidate is attributed to `knowledge_scope: "project"` with
  `scope_owner: %{"kind" => "project", "id" => project_id}` so `subject_key`
  matches project-scoped entries. Only what takes effect is kept: `explicit`
  candidates with no active entry on that `subject_key` activate automatically,
  and matching active entries reinforce their evidence without mutating values
  or evicting original provenance. An `inferred` or conflicting value is not
  written (`not_retained`): nothing would ever promote it.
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

        Repo.transaction(fn ->
          entries =
            Enum.map(candidates, fn candidate ->
              normalized =
                candidate
                |> Map.take(~w(kind subject value confidence source_refs source_attribution))
                |> Map.put("knowledge_scope", "project")
                |> Map.put("scope_owner", %{"kind" => "project", "id" => project_id})

              apply_context_candidate(project_id, agent_id, obligation_id, normalized)
            end)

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
      Enum.all?(source_refs, &(is_binary(&1) and nonempty?(&1) and byte_size(&1) <= 512)) and
      valid_source_attribution?(candidate["source_attribution"], source_refs)
  end

  defp valid_group_triage_candidate?(_candidate), do: false

  defp valid_source_attribution?(nil, _source_refs), do: true

  defp valid_source_attribution?(attribution, source_refs) when is_list(attribution) do
    length(attribution) <= 10 and
      Enum.all?(attribution, fn
        %{"source_ref" => ref} when is_binary(ref) -> ref in source_refs
        _other -> false
      end)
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

  defp apply_context_candidate(project_id, agent_id, obligation_id, candidate) do
    kind = candidate["kind"]
    subject = String.trim(candidate["subject"])
    value = String.trim(candidate["value"])
    source_refs = candidate["source_refs"] |> Enum.uniq() |> Enum.sort()

    subject_identity =
      if candidate["knowledge_scope"] do
        [
          candidate["knowledge_scope"],
          get_in(candidate, ["scope_owner", "id"]) || "",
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

    active = lock_active_context(project_id, kind, subject_key)
    state = context_state(candidate, active)

    cond do
      active != nil and active.value_key == value_key ->
        reinforce_context(active, source_refs, obligation_id, candidate)

      state != "active" ->
        %{"state" => "ignored", "disposition" => "not_retained"}

      true ->
        insert_context_entry(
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
          obligation_id
        )
    end
  end

  defp lock_active_context(project_id, kind, subject_key) do
    case Repo.query(
           """
           SELECT entry_id, value_key, payload
           FROM triage_context_entries
           WHERE project_id = $1 AND kind = $2 AND subject_key = $3 AND state = 'active'
           FOR UPDATE
           """,
           [project_id, kind, subject_key]
         ) do
      {:ok, %{rows: [[entry_id, value_key, payload]]}} ->
        %{entry_id: entry_id, value_key: value_key, payload: payload}

      _other ->
        nil
    end
  end

  defp reinforce_context(active, source_refs, obligation_id, candidate) do
    old_refs = active.payload["source_refs"] || []
    new_refs = source_refs |> Enum.uniq() |> Enum.reject(&(&1 in old_refs)) |> Enum.sort()
    refs = Enum.take(old_refs ++ new_refs, 20)

    payload =
      active.payload
      |> Map.put("source_refs", refs)
      |> Map.put("last_obligation_id", obligation_id)
      |> merge_context_attribution(candidate)

    Repo.query!(
      "UPDATE triage_context_entries SET payload = $2, updated_at = statement_timestamp() WHERE entry_id = $1",
      [active.entry_id, payload]
    )

    %{"entry_id" => active.entry_id, "state" => "active", "disposition" => "reinforced"}
  end

  defp merge_context_attribution(payload, candidate) do
    if candidate["source_attribution"] do
      attribution =
        ((payload["source_attribution"] || []) ++ candidate["source_attribution"])
        |> Enum.uniq_by(& &1["source_ref"])
        |> Enum.filter(&(&1["source_ref"] in payload["source_refs"]))
        |> Enum.take(20)

      Map.put(payload, "source_attribution", attribution)
    else
      payload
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
         obligation_id
       ) do
    payload =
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
          {:ok, %{rows: [[stored_id, stored_state]]}} ->
            %{
              "entry_id" => stored_id,
              "state" => stored_state,
              "disposition" => "duplicate"
            }

          _other ->
            Repo.rollback(:conflict)
        end

      {:error, _reason} ->
        Repo.rollback(:unavailable)
    end
  end

  defp context_state(%{"knowledge_scope" => "unattributed"}, _active), do: "proposed"
  defp context_state(%{"confidence" => "explicit"}, nil), do: "active"
  defp context_state(_candidate, _active), do: "proposed"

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
