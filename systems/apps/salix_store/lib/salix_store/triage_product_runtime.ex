defmodule SalixStore.TriageProductRuntime do
  @moduledoc """
  PostgreSQL store for shared project context entries
  (`triage_context_entries`) and read-only fallback over legacy
  channel-scoped entries (`triage_channel_context_entries`) used by group triage
  (`SalixIM.GroupTriage.Knowledge`) and project Knowledge.
  """

  import SalixStore.TriageContextCandidate,
    only: [
      extract_evidence_timestamp_bounds: 1,
      parse_next_check_at: 1,
      prepare_context_candidate: 3
    ]

  alias SalixStore.{CredentialRedaction, Repo, TriageContextCandidate, TriageContextQuery}

  @max_recent 100
  @max_group_triage_candidates 3
  @max_context_subject_chars 160
  @max_context_value_chars 2_000
  @max_resolution_note_chars 500
  @resolve_reasons ~w(evidenced_completion obsolete cancelled follow_up_expired)
  @retired_watermark_page_size 200

  @doc """
  Records durable `project_fact`, `decision`, and `follow_up` context candidates
  learned by group triage (`SalixIM.GroupTriage`) or `knowledge.record` into
  `triage_context_entries`.

  Only what takes effect is kept: `inferred` / `unattributed` candidates return
  `not_retained` before any duplicate or reinforcement check; `explicit`
  candidates with no active entry on that `subject_key` activate automatically;
  matching active entries reinforce only when persisted evidence changes
  (zero-UPDATE idempotent replay without mutating values, `updated_at`, or
  original provenance); conflicting `explicit` values atomically supersede
  (`proposed` -> `superseded` -> `active`) only when both the active entry and
  incoming candidate carry complete verified explicit timestamps and the
  incoming timestamp is strictly newer; passing `supersedes_entry_id` also
  atomically supersedes an active `project`-scoped `project_fact` / `decision` /
  `follow_up` entry in the same `project_id` across subjects or kinds (and
  unlocks legacy unwatermarked rows) while enforcing strict verified watermark
  monotonicity;
  all other conflicts (missing/out-of-scope target,
  missing/incomplete/older/same-timestamp) and replays of superseded/resolved
  entries return `stale_ignored`.
  """
  @spec record_group_triage_context(String.t(), String.t(), String.t(), [map()], keyword()) ::
          {:ok, map()} | {:error, :invalid | :unavailable}
  def record_group_triage_context(project_id, agent_id, batch_id, candidates, opts \\ [])

  def record_group_triage_context(project_id, agent_id, batch_id, candidates, opts)
      when is_binary(project_id) and is_binary(agent_id) and is_binary(batch_id) and
             is_list(candidates) and is_list(opts) do
    cond do
      opts != [] ->
        {:error, :invalid}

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
          # order (including cross-subject/kind supersede targets) so concurrent
          # inserts and corrections serialize without deadlocks under PostgreSQL
          # READ COMMITTED.
          target_subjects = lookup_supersede_lock_subjects!(project_id, prepared)

          (Enum.map(prepared, &{&1.kind, &1.subject_key}) ++ target_subjects)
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

  def record_group_triage_context(_project_id, _agent_id, _batch_id, _candidates, _opts),
    do: {:error, :invalid}

  @doc "Marks an active `project`-scoped context entry as `resolved` (idempotent on resolved/superseded)."
  @spec resolve_project_context(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :invalid | :not_found | :unavailable}
  def resolve_project_context(project_id, agent_id, entry_id, opts \\ [])

  def resolve_project_context(pid, aid, eid, opts)
      when is_binary(pid) and is_binary(aid) and is_binary(eid) and is_list(opts) do
    reason = Keyword.get(opts, :reason, "evidenced_completion")
    raw_note = Keyword.get(opts, :note)

    with true <- Keyword.keys(opts) -- [:reason, :note] == [],
         true <- nonempty?(pid) and nonempty?(aid) and nonempty?(eid) and byte_size(eid) <= 256,
         true <- reason in @resolve_reasons,
         {:ok, note} <- normalize_resolution_note(raw_note) do
      case Repo.transaction(fn -> do_resolve_project_context!(pid, aid, eid, reason, note) end) do
        {:ok, result} -> {:ok, result}
        {:error, :invalid} -> {:error, :invalid}
        {:error, :not_found} -> {:error, :not_found}
        {:error, _reason} -> {:error, :unavailable}
      end
    else
      _ -> {:error, :invalid}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def resolve_project_context(_pid, _aid, _eid, _opts), do: {:error, :invalid}

  defp normalize_resolution_note(nil), do: {:ok, nil}

  defp normalize_resolution_note(note) when is_binary(note) do
    case String.trim(note) do
      "" -> {:ok, nil}
      t -> if String.length(t) <= @max_resolution_note_chars, do: {:ok, t}, else: :error
    end
  end

  defp normalize_resolution_note(_), do: :error

  defp do_resolve_project_context!(pid, aid, eid, reason, note) do
    q1 =
      "SELECT kind, subject_key FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 AND kind IN ('project_fact', 'decision', 'follow_up') AND payload->>'knowledge_scope' = 'project'"

    q2 =
      "SELECT state, payload, superseded_by FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 FOR UPDATE"

    with {:ok, %{rows: [[kind, sk]]}} <- Repo.query(q1, [pid, eid]),
         :ok <-
           if(reason == "follow_up_expired" and kind != "follow_up", do: :invalid, else: :ok),
         :ok <- lock_subject_xact!(pid, kind, sk),
         {:ok, %{rows: [[state, payload, sup_by]]}} <- Repo.query(q2, [pid, eid]) do
      case state do
        "active" ->
          now = SystemsClock.utc_now()
          next = Map.merge(payload, %{"resolved_reason" => reason, "resolved_by_agent_id" => aid})
          next = if note, do: Map.put(next, "resolution_note", note), else: next

          Repo.query!(
            "UPDATE triage_context_entries SET state = 'resolved', resolved_at = $3, updated_at = $3, payload = $4 WHERE project_id = $1 AND entry_id = $2 AND state = 'active'",
            [pid, eid, now, next]
          )

          %{
            "entry_id" => eid,
            "state" => "resolved",
            "disposition" => "resolved",
            "resolved_reason" => reason
          }

        "resolved" ->
          %{"entry_id" => eid, "state" => "resolved", "disposition" => "already_resolved"}

        "superseded" ->
          %{
            "entry_id" => eid,
            "state" => "superseded",
            "disposition" => "already_superseded",
            "superseded_by" => sup_by
          }

        _ ->
          Repo.rollback(:not_found)
      end
    else
      :invalid -> Repo.rollback(:invalid)
      {:ok, %{rows: []}} -> Repo.rollback(:not_found)
      {:error, _} -> Repo.rollback(:unavailable)
    end
  end

  @doc """
  Moves a due active `project`-scoped `follow_up` to a later future `next_check_at`.

  The replacement entry keeps the content, sources, and evidence watermark of the
  locked entry, so it is not new evidence. An exact replay returns `duplicate`.
  A missing, retired, or not yet due target returns `stale_ignored`. A malformed or
  credential-bearing entry returns `{:error, :invalid}` and stays unchanged.
  """
  @spec reschedule_due_follow_up(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          DateTime.t() | String.t() | integer(),
          keyword()
        ) :: {:ok, map()} | {:error, :invalid | :unavailable}
  def reschedule_due_follow_up(project_id, agent_id, obligation_id, entry_id, next_at, opts \\ [])

  def reschedule_due_follow_up(pid, aid, obligation_id, eid, next_at, []) do
    with true <- Enum.all?([pid, aid, obligation_id, eid], &nonempty?/1),
         true <- byte_size(eid) <= 256,
         {:ok, next_at} <- parse_next_check_at(next_at) do
      case Repo.transaction(fn -> do_reschedule!(pid, aid, obligation_id, eid, next_at) end) do
        {:ok, result} -> {:ok, result}
        {:error, :invalid} -> {:error, :invalid}
        {:error, _reason} -> {:error, :unavailable}
      end
    else
      _ -> {:error, :invalid}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def reschedule_due_follow_up(_pid, _aid, _obligation_id, _eid, _next_at, _opts),
    do: {:error, :invalid}

  defp do_reschedule!(pid, aid, obligation_id, eid, next_at) do
    from =
      "FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 AND kind = 'follow_up' AND payload->>'knowledge_scope' = 'project'"

    # Same order as record and resolve: slot advisory lock first, then the row lock.
    with {:ok, %{rows: [[sk]]}} <- Repo.query("SELECT subject_key #{from}", [pid, eid]),
         :ok <- lock_subject_xact!(pid, "follow_up", sk),
         {:ok, %{rows: [[state, payload, due_at, sup_by]]}} <-
           Repo.query(
             "SELECT state, payload, next_check_at, superseded_by #{from} FOR UPDATE",
             [pid, eid]
           ) do
      now = SystemsClock.utc_now()

      cond do
        state == "superseded" and is_binary(sup_by) ->
          replayed_reschedule(pid, sk, obligation_id, eid, sup_by, next_at)

        state == "active" and due_at != nil and DateTime.compare(due_at, now) != :gt and
          DateTime.compare(next_at, now) == :gt and DateTime.compare(next_at, due_at) == :gt ->
          unless reschedulable_payload?(payload), do: Repo.rollback(:invalid)
          candidate = Map.merge(payload, %{"kind" => "follow_up", "next_check_at" => next_at})
          item = prepare_context_candidate(pid, candidate, 0)
          # The replacement must stay in the slot this transaction locked.
          if item.subject_key != sk, do: Repo.rollback(:invalid)

          next_payload =
            Map.merge(payload, %{
              "entry_id" => item.entry_id,
              "obligation_id" => obligation_id,
              "last_obligation_id" => obligation_id
            })

          %{entry_id: eid}
          |> replace_context_entries(pid, aid, item, next_payload)
          |> Map.put("subject", payload["subject"])

        true ->
          stale_ignored(eid)
      end
    else
      {:ok, _} -> stale_ignored(eid)
      {:error, _} -> Repo.rollback(:unavailable)
    end
  end

  defp reschedulable_payload?(%{"subject" => s, "value" => v, "source_refs" => [_ | _] = refs}) do
    Enum.all?([s, v | refs], &nonempty?/1) and
      not CredentialRedaction.contains_credential?([s, v, "#{s}: #{v}" | refs])
  end

  defp reschedulable_payload?(_payload), do: false

  # Reinforcement changes last_obligation_id, so only the original obligation_id
  # proves that this same request made the successor.
  defp replayed_reschedule(pid, sk, obligation_id, eid, successor_id, next_at) do
    sql =
      "SELECT payload FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 AND kind = 'follow_up' AND subject_key = $3 AND state = 'active' AND next_check_at = $4 AND payload->>'obligation_id' = $5 AND payload->>'knowledge_scope' = 'project'"

    case Repo.query(sql, [pid, successor_id, sk, next_at, obligation_id]) do
      {:ok, %{rows: [[payload]]}} ->
        unless reschedulable_payload?(payload), do: Repo.rollback(:invalid)

        %{
          "entry_id" => successor_id,
          "state" => "active",
          "disposition" => "duplicate",
          "subject" => payload["subject"],
          "next_check_at" => DateTime.to_iso8601(next_at)
        }

      {:ok, %{rows: []}} ->
        stale_ignored(eid)

      {:error, _} ->
        Repo.rollback(:unavailable)
    end
  end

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
    due_before = Keyword.get(opts, :due_before)

    if Keyword.keys(opts) --
         [:limit, :query, :entry_ids, :kinds, :knowledge_scopes, :channel, :due_before] == [] and
         nonempty?(project_id) and
         valid_channel_opt?(channel) and
         (is_nil(due_before) or
            (match?(%DateTime{}, due_before) and is_nil(channel) and entry_ids == [])) and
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
                   nil,
                   due_before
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

  defp read_channel_active_context(pid, lim, nil, [], k, s, ch),
    do: run_ctx_query(active_context_query(pid, lim, k, s, ch))

  defp read_channel_active_context(pid, lim, nil, ids, k, s, ch),
    do: run_ctx_query(combined_active_context_query(pid, lim, ids, k, s, ch), lim)

  defp read_channel_active_context(pid, lim, query, ids, k, s, ch) do
    with {:ok, terms} <- TriageContextQuery.query_terms(query) do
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
         } = candidate
       )
       when kind in ["project_fact", "decision", "follow_up"] and
              confidence in ["explicit", "inferred"] and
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
      valid_supersedes_entry_id?(candidate["supersedes_entry_id"]) and
      valid_follow_up_fields?(kind, candidate) and
      candidate["knowledge_scope"] in [nil, "project", "unattributed"]
  end

  defp valid_group_triage_candidate?(_candidate), do: false

  defp valid_follow_up_fields?("follow_up", candidate) do
    match?({:ok, %DateTime{}}, parse_next_check_at(candidate["next_check_at"])) and
      candidate["follow_up_basis"] in [nil, "unconfirmed", "reminder_confirmed", "agent_owned"]
  end

  defp valid_follow_up_fields?(_kind, candidate),
    do: is_nil(candidate["next_check_at"]) and is_nil(candidate["follow_up_basis"])

  defp valid_supersedes_entry_id?(nil), do: true

  defp valid_supersedes_entry_id?(id) when is_binary(id),
    do: nonempty?(id) and byte_size(id) <= 256

  defp valid_supersedes_entry_id?(_other), do: false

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
  defdelegate pinned_context_query(pid, ids, k, s, ch), to: TriageContextQuery
  @doc false
  defdelegate active_context_query(pid, lim, k, s, ch, due_before \\ nil), to: TriageContextQuery
  @doc false
  defdelegate combined_active_context_query(pid, lim, ids, k, s, ch), to: TriageContextQuery
  @doc false
  defdelegate combined_matching_context_query(
                pid,
                lim,
                t,
                ids,
                k,
                s,
                ch,
                now \\ SystemsClock.utc_now()
              ),
              to: TriageContextQuery

  @doc false
  defdelegate matching_context_query(
                pid,
                lim,
                t,
                k,
                s,
                ch,
                now \\ SystemsClock.utc_now(),
                due_before \\ nil
              ),
              to: TriageContextQuery

  defp read_pinned_context(_project_id, [], _kinds, _scopes, _channel), do: {:ok, []}

  defp read_pinned_context(project_id, entry_ids, kinds, scopes, channel),
    do: run_ctx_query(pinned_context_query(project_id, entry_ids, kinds, scopes, channel))

  defp read_active_context(project_id, limit, nil, kinds, scopes, channel, due_before),
    do: run_ctx_query(active_context_query(project_id, limit, kinds, scopes, channel, due_before))

  defp read_active_context(project_id, limit, query, kinds, scopes, channel, due_before) do
    with {:ok, terms} <- TriageContextQuery.query_terms(query) do
      if terms == [],
        do: {:ok, []},
        else:
          run_ctx_query(
            matching_context_query(
              project_id,
              limit,
              terms,
              kinds,
              scopes,
              channel,
              SystemsClock.utc_now(),
              due_before
            )
          )
    end
  end

  defp lock_subject_xact!(project_id, kind, subject_key) do
    {k1, k2} =
      advisory_lock_keys(
        Enum.intersperse(["triage-subject-v1", project_id, kind, subject_key], <<0>>)
      )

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
      evidence_bounds: evidence_bounds,
      supersedes_entry_id: supersedes_entry_id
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

      target =
        if is_binary(supersedes_entry_id),
          do: find_active_by_id!(project_id, supersedes_entry_id),
          else: nil

      retry_or = fn
        :retry when retries > 0 ->
          apply_context_candidate(project_id, agent_id, obligation_id, item, retries - 1)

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
                evidence_ts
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

        is_binary(supersedes_entry_id) and target == nil ->
          stale_ignored(if(active != nil, do: active.entry_id, else: supersedes_entry_id))

        active != nil and active.value_key == value_key ->
          reinforce_context(active, source_refs, obligation_id, candidate, evidence_ts)
          |> retry_or.()

        active != nil ->
          handle_conflicting_candidate(
            active,
            project_id,
            agent_id,
            obligation_id,
            item,
            evidence_ts
          )
          |> retry_or.()

        true ->
          case retired_slot_watermark_conflict!(project_id, kind, subject_key, evidence_ts) do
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
                item.next_check_at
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

      {{:ok, in_ms}, :unknown}
      when is_binary(supersedes_entry_id) and supersedes_entry_id == active.entry_id ->
        case retired_evidence_watermark(active.payload) do
          {:ok, known_ms} -> in_ms > known_ms
          :unknown -> true
        end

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
         evidence_ts
       ) do
    sup = item.supersedes_entry_id

    with true <- can_supersede?(active, evidence_ts, sup),
         %{} = fresh <- lock_active_for_update!(active.entry_id) || :retry do
      if can_supersede?(fresh, evidence_ts, sup),
        do:
          supersede_context_entry(
            fresh,
            project_id,
            agent_id,
            obligation_id,
            item,
            evidence_ts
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
                  evidence_ts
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
         evidence_ts
       ) do
    payload =
      build_entry_payload(
        item.entry_id,
        obligation_id,
        item.kind,
        item.candidate,
        item.source_refs,
        evidence_ts
      )

    replace_context_entries(targets, project_id, agent_id, item, payload)
  end

  defp replace_context_entries(targets, project_id, agent_id, item, payload) do
    [primary | _] = list = List.wrap(targets)

    row =
      {item.entry_id, project_id, agent_id, item.kind, item.subject_key, item.value_key,
       item.evidence_key}

    case insert_row(row, "proposed", payload, item.next_check_at, "entry_id") do
      {:ok, %{rows: [[new_id]]}} ->
        Repo.query!(
          "UPDATE triage_context_entries SET state = 'superseded', superseded_by = $2, updated_at = statement_timestamp() WHERE entry_id = ANY($1::text[]) AND state = 'active'",
          [list |> Enum.map(& &1.entry_id) |> Enum.sort(), new_id]
        )

        Repo.query!(
          "UPDATE triage_context_entries SET state = 'active', updated_at = statement_timestamp() WHERE entry_id = $1",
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

  defp lookup_supersede_lock_subjects!(project_id, prepared) do
    ids = for %{supersedes_entry_id: id} <- prepared, is_binary(id), uniq: true, do: id

    sql =
      "SELECT kind, subject_key FROM triage_context_entries WHERE project_id = $1 AND entry_id = ANY($2::text[]) AND state = 'active' AND kind IN ('project_fact', 'decision', 'follow_up') AND payload->>'knowledge_scope' = 'project'"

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
      "SELECT entry_id, value_key, payload FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 AND state = 'active' AND kind IN ('project_fact', 'decision', 'follow_up') AND payload->>'knowledge_scope' = 'project'"

    case Repo.query(sql, [project_id, entry_id]) do
      {:ok, %{rows: [[id, vk, payload]]}} -> %{entry_id: id, value_key: vk, payload: payload}
      {:ok, %{rows: []}} -> nil
      {:error, _} -> Repo.rollback(:unavailable)
    end
  end

  defp retired_slot_watermark_conflict!(project_id, kind, subject_key, evidence_ts) do
    case scan_retired_watermark!(project_id, kind, subject_key, nil, :unknown) do
      {:ok, max_wm, wid} ->
        if match?({:ok, ms} when ms > max_wm, evidence_ts), do: :ok, else: {:stale, wid}

      :unknown ->
        :ok
    end
  end

  defp scan_retired_watermark!(pid, kind, sk, after_id, acc) do
    sql =
      "SELECT t.entry_id, t.payload, s.entry_id, s.payload FROM triage_context_entries t LEFT JOIN triage_context_entries s ON s.entry_id = t.superseded_by WHERE t.project_id = $1 AND t.kind = $2 AND t.subject_key = $3 AND t.state IN ('superseded', 'resolved') AND ($4::text IS NULL OR t.entry_id > $4) ORDER BY t.entry_id ASC LIMIT #{@retired_watermark_page_size}"

    case Repo.query(sql, [pid, kind, sk, after_id]) do
      {:ok, %{rows: rows}} ->
        next = max_retired_watermark(rows, acc)

        if length(rows) == @retired_watermark_page_size,
          do: scan_retired_watermark!(pid, kind, sk, hd(List.last(rows)), next),
          else: next

      {:error, _} ->
        Repo.rollback(:unavailable)
    end
  end

  defp max_retired_watermark(rows, acc) do
    Enum.reduce(rows, acc, fn [t_id, tp, s_id, sp], cur ->
      best =
        case {retired_evidence_watermark(tp), retired_evidence_watermark(sp)} do
          {{:ok, tv}, {:ok, sv}} when sv >= tv -> {:ok, sv, s_id || t_id}
          {{:ok, tv}, _} -> {:ok, tv, t_id}
          {_, {:ok, sv}} -> {:ok, sv, s_id || t_id}
          _ -> :unknown
        end

      case {cur, best} do
        {:unknown, b} -> b
        {{:ok, a, oid}, {:ok, b, id}} when b > a or (b == a and id > oid) -> {:ok, b, id}
        _ -> cur
      end
    end)
  end

  defp retired_evidence_watermark(%{} = p) do
    ms = p["evidence_at_ms"]
    c = if p["evidence_ts_explicit"] == true and is_integer(ms) and ms >= 0, do: [ms], else: []
    a = with {:ok, %{max_ms: m}} <- extract_evidence_timestamp_bounds(p), do: [m], else: (_ -> [])
    if c ++ a == [], do: :unknown, else: {:ok, Enum.max(c ++ a)}
  end

  defp retired_evidence_watermark(_), do: :unknown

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

  @doc false
  defdelegate parse_message_ts_ms(raw), to: TriageContextCandidate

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
      |> Map.merge(Map.take(candidate, ~w(knowledge_scope scope_owner follow_up_basis)))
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

  defp insert_row({id, pid, aid, kind, sk, vk, ek}, state, payload, next_check_at, ret) do
    q =
      "INSERT INTO triage_context_entries (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload, next_check_at) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10) ON CONFLICT (project_id, kind, subject_key, value_key, evidence_key) DO NOTHING RETURNING #{ret}"

    Repo.query(q, [id, pid, aid, kind, sk, vk, ek, state, payload, next_check_at])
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
         next_check_at
       ) do
    payload =
      build_entry_payload(entry_id, obligation_id, kind, candidate, source_refs, evidence_ts)

    row = {entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key}

    case insert_row(row, state, payload, next_check_at, "entry_id, state") do
      {:ok, %{rows: [[stored_id, stored_state]]}} ->
        %{"entry_id" => stored_id, "state" => stored_state, "disposition" => "created"}

      {:ok, %{rows: []}} ->
        case lock_exact_context!(project_id, kind, subject_key, value_key, evidence_key) do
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
