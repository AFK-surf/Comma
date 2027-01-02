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

  alias SalixStore.{Repo, TriageContextCandidate, TriageContextMerge, TriageContextQuery}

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
          {:ok, map()}
          | {:error,
             :invalid
             | :unavailable
             | :too_many_sources
             | :kind_mismatch
             | :source_timestamp_conflict
             | :source_attribution_conflict
             | :follow_up_reschedule_requires_newer_source
             | :reclassify_requires_decision_target}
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

          locked_subjects =
            (Enum.map(prepared, &{&1.kind, &1.subject_key}) ++ target_subjects)
            |> Enum.uniq()
            |> Enum.sort()

          Enum.each(locked_subjects, fn {kind, subject_key} ->
            lock_subject_xact!(project_id, kind, subject_key)
          end)

          locked_set = MapSet.new(locked_subjects)

          entries =
            prepared
            |> Enum.map(fn item ->
              res =
                apply_context_candidate(project_id, agent_id, obligation_id, item, locked_set)

              {item.idx, explain_stale(res, project_id, item.supersedes_entry_id)}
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
          {:ok, summary} ->
            {:ok, summary}

          {:error, reason}
          when reason in [
                 :too_many_sources,
                 :kind_mismatch,
                 :source_timestamp_conflict,
                 :source_attribution_conflict,
                 :follow_up_reschedule_requires_newer_source,
                 :reclassify_requires_decision_target
               ] ->
            {:error, reason}

          {:error, _reason} ->
            {:error, :unavailable}
        end
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def record_group_triage_context(_project_id, _agent_id, _batch_id, _candidates, _opts),
    do: {:error, :invalid}

  @doc "Moves the next check of a due follow-up without changing its evidence."
  @spec defer_due_follow_up(String.t(), String.t(), String.t(), term(), String.t() | nil) ::
          {:ok, map()} | {:error, :invalid | :not_due | :unavailable}
  def defer_due_follow_up(pid, aid, eid, next_check_at, note) do
    with true <- nonempty?(pid) and nonempty?(aid) and nonempty?(eid) and byte_size(eid) <= 256,
         {:ok, next} <- parse_next_check_at(next_check_at),
         {:ok, note} <- normalize_resolution_note(note) do
      Repo.transaction(fn ->
        with [{"follow_up", key}] <-
               lookup_supersede_lock_subjects!(pid, [%{supersedes_entry_id: eid}]),
             :ok <- lock_subject_xact!(pid, "follow_up", key),
             %{entry_id: ^eid} <- lock_active_context!(pid, "follow_up", key),
             %{entry_id: ^eid, kind: "follow_up"} = target <- lock_active_for_update!(eid) do
          defer_locked_follow_up!(pid, aid, target, next, note)
        else
          [{kind, _key}] when kind != "follow_up" -> Repo.rollback(:not_due)
          _ -> explain_stale(stale_ignored(eid), pid, eid)
        end
      end)
    else
      _ -> {:error, :invalid}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp defer_locked_follow_up!(pid, aid, target, next, note) do
    now = SystemsClock.utc_now()

    if is_nil(target.next_check_at) or DateTime.compare(target.next_check_at, now) == :gt,
      do: Repo.rollback(:not_due)

    if DateTime.compare(next, now) != :gt or
         DateTime.compare(next, DateTime.add(now, 90, :day)) == :gt,
       do: Repo.rollback(:invalid)

    # Derive the new identity from the schedule, but keep the locked evidence verbatim.
    item = prepare_context_candidate(pid, Map.put(target.payload, "next_check_at", next), 0)

    payload =
      Map.merge(target.payload, %{
        "entry_id" => item.entry_id,
        "last_checked_at" => DateTime.to_iso8601(now),
        "last_checked_by" => aid
      })

    payload =
      if note,
        do: Map.put(payload, "last_checked_note", note),
        else: Map.delete(payload, "last_checked_note")

    case replace_context_entries(target, pid, aid, item, payload) do
      %{"disposition" => "superseded"} = result ->
        result
        |> Map.delete("superseded_entry_ids")
        |> Map.put("disposition", "deferred")
        |> Map.put("next_check_at", DateTime.to_iso8601(next))

      ignored ->
        explain_stale(ignored, pid, target.entry_id)
    end
  end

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
                    extract(epoch FROM updated_at) * 1000,
                    updated_at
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
    due_after = Keyword.get(opts, :due_after)
    after_cursor = Keyword.get(opts, :after_cursor)

    if Keyword.keys(opts) --
         [
           :limit,
           :query,
           :entry_ids,
           :kinds,
           :knowledge_scopes,
           :channel,
           :due_before,
           :due_after,
           :after_cursor
         ] == [] and
         nonempty?(project_id) and
         valid_channel_opt?(channel) and
         (is_nil(due_before) or
            (match?(%DateTime{}, due_before) and is_nil(channel) and entry_ids == [])) and
         (is_nil(due_after) or
            (match?(%DateTime{}, due_after) and match?(%DateTime{}, due_before) and
               is_nil(channel) and entry_ids == [] and is_nil(query))) and
         valid_after_cursor_opt?(after_cursor, query, channel, entry_ids, due_before, due_after) and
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
                   due_before,
                   due_after,
                   after_cursor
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

  defp valid_after_cursor_opt?(nil, _query, _channel, _entry_ids, _due_before, _due_after),
    do: true

  defp valid_after_cursor_opt?(
         {:recent, %DateTime{}, entry_id},
         nil,
         nil,
         [],
         nil,
         nil
       ),
       do:
         is_binary(entry_id) and String.valid?(entry_id) and nonempty?(entry_id) and
           byte_size(entry_id) <= 256 and not String.contains?(entry_id, <<0>>)

  defp valid_after_cursor_opt?(
         {:due, %DateTime{}, entry_id},
         nil,
         nil,
         [],
         %DateTime{},
         nil
       ),
       do:
         is_binary(entry_id) and String.valid?(entry_id) and nonempty?(entry_id) and
           byte_size(entry_id) <= 256 and not String.contains?(entry_id, <<0>>)

  defp valid_after_cursor_opt?(_cursor, _query, _channel, _entry_ids, _due_before, _due_after),
    do: false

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
              is_binary(subject) and is_binary(value) and is_list(source_refs) do
    trimmed_subject = String.trim(subject)
    trimmed_value = String.trim(value)
    merge_ids = candidate["merge_entry_ids"]
    sup_id = candidate["supersedes_entry_id"]

    valid_refs_count? =
      if is_list(merge_ids) or (kind == "project_fact" and is_binary(sup_id)),
        do: length(source_refs) <= 10,
        else: source_refs != [] and length(source_refs) <= 10

    trimmed_subject != "" and
      String.length(trimmed_subject) <= @max_context_subject_chars and
      trimmed_value != "" and
      String.length(trimmed_value) <= @max_context_value_chars and
      valid_refs_count? and
      length(source_refs) == length(Enum.uniq(source_refs)) and
      Enum.all?(source_refs, &(is_binary(&1) and nonempty?(&1) and byte_size(&1) <= 512)) and
      valid_source_attribution?(candidate["source_attribution"], source_refs) and
      valid_supersedes_entry_id?(sup_id) and
      TriageContextMerge.valid_merge_entry_ids?(merge_ids, sup_id) and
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
  defdelegate active_context_query(
                pid,
                lim,
                k,
                s,
                ch,
                due_before \\ nil,
                due_after \\ nil,
                after_cursor \\ nil
              ),
              to: TriageContextQuery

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

  defp read_active_context(
         project_id,
         limit,
         nil,
         kinds,
         scopes,
         channel,
         due_before,
         due_after,
         after_cursor
       ),
       do:
         run_ctx_query(
           active_context_query(
             project_id,
             limit,
             kinds,
             scopes,
             channel,
             due_before,
             due_after,
             after_cursor
           )
         )

  defp read_active_context(
         project_id,
         limit,
         query,
         kinds,
         scopes,
         channel,
         due_before,
         nil,
         nil
       ) do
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

  defp apply_context_candidate(
         project_id,
         agent_id,
         obligation_id,
         item,
         locked_subjects,
         retries \\ 1
       ) do
    %{candidate: candidate, evidence_bounds: evidence_bounds} = item

    evidence_ts =
      case evidence_bounds do
        {:ok, %{max_ms: max_ms, complete?: true}} -> {:ok, max_ms}
        _ -> :none
      end

    if candidate["confidence"] != "explicit" or candidate["knowledge_scope"] == "unattributed" do
      %{"state" => "ignored", "disposition" => "not_retained"}
    else
      if is_list(item.merge_entry_ids) do
        handle_merge_entries(project_id, agent_id, obligation_id, item, locked_subjects)
      else
        apply_single_context_candidate(
          project_id,
          agent_id,
          obligation_id,
          item,
          evidence_ts,
          locked_subjects,
          retries
        )
      end
    end
  end

  defp apply_single_context_candidate(
         project_id,
         agent_id,
         obligation_id,
         item,
         evidence_ts,
         locked_subjects,
         retries
       ) do
    %{
      candidate: candidate,
      kind: kind,
      subject_key: subject_key,
      value_key: value_key,
      evidence_key: evidence_key,
      entry_id: entry_id,
      source_refs: source_refs,
      supersedes_entry_id: supersedes_entry_id
    } = item

    active = lock_active_context!(project_id, kind, subject_key)

    target =
      if is_binary(supersedes_entry_id),
        do: find_active_by_id!(project_id, supersedes_entry_id),
        else: nil

    retry_or = fn
      :retry when retries > 0 ->
        apply_context_candidate(
          project_id,
          agent_id,
          obligation_id,
          item,
          locked_subjects,
          retries - 1
        )

      :retry ->
        Repo.rollback(:unavailable)

      result ->
        result
    end

    demote_decision_to_fact? =
      target != nil and target.kind == "decision" and kind == "project_fact" and
        supersedes_entry_id == target.entry_id

    cond do
      source_refs == [] and target == nil ->
        stale_ignored(if(active != nil, do: active.entry_id, else: supersedes_entry_id))

      source_refs == [] and not demote_decision_to_fact? ->
        Repo.rollback(:reclassify_requires_decision_target)

      demote_decision_to_fact? ->
        handle_demote_decision_to_fact(
          target,
          active,
          project_id,
          agent_id,
          obligation_id,
          item,
          evidence_ts
        )
        |> retry_or.()

      true ->
        exact = lock_exact_context!(project_id, kind, subject_key, value_key, evidence_key)

        cond do
          exact != nil and
              (exact.state != "active" or
                 (kind != "follow_up" and (is_nil(target) or target.entry_id == exact.entry_id))) ->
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
            case find_follow_up_supersede_replay_target(
                   project_id,
                   item,
                   evidence_ts,
                   active
                 ) do
              {:ok, old_target} ->
                check_provenance_conflicts!(item, [active, old_target])

                %{
                  "entry_id" => active.entry_id,
                  "state" => "active",
                  "disposition" => "duplicate"
                }

              :no_match ->
                stale_ignored(if(active != nil, do: active.entry_id, else: supersedes_entry_id))
            end

          active != nil and active.value_key == value_key ->
            if kind == "follow_up", do: check_provenance_conflicts!(item, [active])

            reinforce_context(active, item, obligation_id, evidence_ts)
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

  defp handle_demote_decision_to_fact(
         target,
         active,
         project_id,
         agent_id,
         obligation_id,
         item,
         evidence_ts
       ) do
    locked =
      if active == nil do
        case lock_active_for_update!(target.entry_id) do
          %{kind: "decision"} = fresh_target -> {:ok, fresh_target, nil}
          _ -> :retry
        end
      else
        case lock_active_pair_for_update!(target.entry_id, active.entry_id) do
          {%{kind: "decision"} = fresh_target, fresh_active} ->
            {:ok, fresh_target, fresh_active}

          _ ->
            :retry
        end
      end

    with {:ok, fresh_target, fresh_active} <- locked do
      same_subject_and_value? =
        same_normalized_subject?(fresh_target.payload["subject"], item.candidate["subject"]) and
          fresh_target.value_key == item.value_key

      allowed_target_update? =
        if same_subject_and_value? do
          item.source_refs == [] or
            (match?({:ok, _}, evidence_ts) and
               can_demote_target?(fresh_target, evidence_ts, item.supersedes_entry_id))
        else
          item.source_refs != [] and
            can_supersede?(fresh_target, evidence_ts, item.supersedes_entry_id)
        end

      if not allowed_target_update? do
        stale_ignored(fresh_target.entry_id)
      else
        reinforce_occupied? = fresh_active != nil and fresh_active.value_key == item.value_key

        provenance_targets =
          if reinforce_occupied?, do: [fresh_active, fresh_target], else: [fresh_target]

        merged_refs = TriageContextMerge.prepare_merged_refs!(item, provenance_targets)
        effective_ts = demote_effective_evidence_ts(fresh_target, evidence_ts)

        cond do
          merged_refs == [] or
              Enum.any?(merged_refs, &SalixStore.CredentialRedaction.contains_credential?/1) ->
            stale_ignored(fresh_target.entry_id)

          effective_ts == :unknown ->
            stale_ignored(fresh_target.entry_id)

          true ->
            merged_attribution =
              TriageContextMerge.merge_attribution!(
                item,
                provenance_targets,
                merged_refs,
                &sanitize_attribution_item/1
              )

            merged_item =
              TriageContextCandidate.rebuild_merged_identity(
                project_id,
                item,
                merged_refs,
                merged_attribution
              )

            exact =
              lock_exact_context!(
                project_id,
                merged_item.kind,
                merged_item.subject_key,
                merged_item.value_key,
                merged_item.evidence_key
              )

            persist_demote_decision_to_fact(
              fresh_target,
              fresh_active,
              exact,
              project_id,
              agent_id,
              obligation_id,
              merged_item,
              effective_ts
            )
        end
      end
    end
  end

  defp persist_demote_decision_to_fact(
         fresh_target,
         fresh_active,
         exact,
         project_id,
         agent_id,
         obligation_id,
         merged_item,
         effective_ts
       ) do
    cond do
      exact != nil and exact.state != "active" ->
        stale_ignored(exact.entry_id)

      fresh_active == nil and exact != nil and exact.state == "active" ->
        :retry

      fresh_active == nil ->
        case retired_slot_watermark_conflict!(
               project_id,
               merged_item.kind,
               merged_item.subject_key,
               effective_ts
             ) do
          {:stale, ref_id} ->
            stale_ignored(ref_id)

          :ok ->
            supersede_context_entry(
              fresh_target,
              project_id,
              agent_id,
              obligation_id,
              merged_item,
              effective_ts
            )
        end

      fresh_active.value_key == merged_item.value_key ->
        next_payload =
          fresh_active.payload
          |> Map.put("source_refs", merged_item.source_refs)
          |> then(fn payload ->
            case merged_item.candidate["source_attribution"] do
              attrs when is_list(attrs) and attrs != [] ->
                Map.put(payload, "source_attribution", attrs)

              _ ->
                payload
            end
          end)
          |> maybe_advance_evidence_ts(fresh_active, effective_ts)

        changed? =
          next_payload["source_refs"] != fresh_active.payload["source_refs"] or
            next_payload["source_attribution"] != fresh_active.payload["source_attribution"] or
            next_payload["evidence_at_ms"] != fresh_active.payload["evidence_at_ms"] or
            next_payload["evidence_ts_explicit"] != fresh_active.payload["evidence_ts_explicit"]

        disp =
          if changed? do
            Repo.query!(
              "UPDATE triage_context_entries SET payload = $2 WHERE entry_id = $1 AND state = 'active'",
              [fresh_active.entry_id, Map.put(next_payload, "last_obligation_id", obligation_id)]
            )

            "reinforced"
          else
            "duplicate"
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

      not can_supersede?(fresh_active, effective_ts, nil) ->
        stale_ignored(fresh_active.entry_id)

      true ->
        merged_attribution =
          TriageContextMerge.check_overlapping_provenance_conflicts!(
            merged_item,
            [fresh_active],
            &sanitize_attribution_item/1
          )

        merged_item =
          put_in(merged_item.candidate["source_attribution"], merged_attribution)

        supersede_context_entry(
          [fresh_target, fresh_active],
          project_id,
          agent_id,
          obligation_id,
          merged_item,
          effective_ts
        )
    end
  end

  defp same_normalized_subject?(a, b) when is_binary(a) and is_binary(b) do
    String.downcase(String.trim(a)) == String.downcase(String.trim(b))
  end

  defp same_normalized_subject?(_, _), do: false

  defp can_demote_target?(target, evidence_ts, supersedes_entry_id) do
    case {evidence_ts, active_evidence_watermark(target)} do
      {{:ok, in_ms}, {:ok, act_ms}} ->
        in_ms >= act_ms

      {{:ok, in_ms}, :unknown}
      when is_binary(supersedes_entry_id) and supersedes_entry_id == target.entry_id ->
        case retired_evidence_watermark(target.payload) do
          {:ok, known_ms} -> in_ms >= known_ms
          :unknown -> true
        end

      _ ->
        false
    end
  end

  defp demote_effective_evidence_ts(target, evidence_ts) do
    incoming_ms =
      case evidence_ts do
        {:ok, ms} -> [ms]
        _ -> []
      end

    target_ms =
      case active_evidence_watermark(target) do
        {:ok, ms} ->
          [ms]

        :unknown ->
          case retired_evidence_watermark(target.payload) do
            {:ok, ms} -> [ms]
            :unknown -> []
          end
      end

    case incoming_ms ++ target_ms do
      [] -> :unknown
      list -> {:ok, Enum.max(list)}
    end
  end

  defp stale_ignored(id),
    do: %{"entry_id" => id, "state" => "ignored", "disposition" => "stale_ignored"}

  defp explain_stale(%{"disposition" => "stale_ignored"} = result, pid, target) do
    id = result["entry_id"]
    {state, next, active} = stale_target(pid, target || id, MapSet.new())

    {reason, direct} =
      cond do
        is_nil(target) or state == "active" -> {"stale_or_unverified_source", nil}
        state == "superseded" -> {"target_superseded", next}
        state == "resolved" -> {"target_resolved", nil}
        true -> {"target_not_found", nil}
      end

    # The destination can have a newer watermark than the explicit target.
    occupied = state == "active" and id != active and find_active_by_id!(pid, id) != nil
    active = if occupied, do: id, else: active
    details = %{"reason" => reason, "superseded_by" => direct, "active_entry_id" => active}
    Map.merge(result, Map.reject(details, fn {_, value} -> is_nil(value) end))
  end

  defp explain_stale(result, _, _), do: result

  defp stale_target(pid, id, seen) do
    sql = """
    SELECT t.state, t.superseded_by, (
      SELECT a.entry_id FROM triage_context_entries a
      WHERE a.project_id = t.project_id AND a.kind = t.kind
        AND a.subject_key = t.subject_key AND a.state = 'active'
        AND a.payload->>'knowledge_scope' = 'project'
      ORDER BY a.updated_at DESC, a.entry_id DESC LIMIT 1
    ) FROM triage_context_entries t WHERE t.project_id = $1 AND t.entry_id = $2
      AND t.kind IN ('project_fact', 'decision', 'follow_up')
      AND t.payload->>'knowledge_scope' = 'project' LIMIT 1
    """

    [state, next, active] = List.first(Repo.query!(sql, [pid, id]).rows, [nil, nil, nil])

    if state == "superseded" and nonempty?(next) and MapSet.size(seen) < 8 and next not in seen do
      {found, _, successor} = stale_target(pid, next, MapSet.put(seen, id))
      {state, found && next, successor || active}
    else
      {state, nil, active}
    end
  end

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
                  if fresh_active.kind == "follow_up" do
                    reinforce_follow_up_from_supersede!(
                      fresh_active,
                      fresh_target,
                      item,
                      obligation_id,
                      evidence_ts
                    )
                  else
                    apply_reinforce_update!(fresh_active, item, obligation_id, evidence_ts)
                  end

                sup_ek = if fresh_active.kind == "follow_up", do: item.evidence_key, else: nil

                Repo.query!(
                  "UPDATE triage_context_entries SET state = 'superseded', superseded_by = $2, payload = CASE WHEN $3::text IS NULL THEN payload ELSE jsonb_set(payload, '{superseded_by_evidence_key}', to_jsonb($3::text), true) END, updated_at = statement_timestamp() WHERE entry_id = $1 AND state = 'active'",
                  [fresh_target.entry_id, fresh_active.entry_id, sup_ek]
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
    list = List.wrap(targets)

    targets_to_carry =
      if item.kind == "follow_up",
        do: Enum.filter(list, &(&1.kind == "follow_up")),
        else: []

    if item.kind == "follow_up" and length(targets_to_carry) < length(list) do
      check_provenance_conflicts!(item, list)
    end

    if targets_to_carry == [] do
      payload =
        build_entry_payload(
          item.entry_id,
          obligation_id,
          item.kind,
          item.candidate,
          item.source_refs,
          evidence_ts
        )

      source_evidence_key = if item.kind == "follow_up", do: item.evidence_key, else: nil
      replace_context_entries(targets, project_id, agent_id, item, payload, source_evidence_key)
    else
      merged_item =
        TriageContextMerge.carry_follow_up_provenance!(
          project_id,
          item,
          targets_to_carry,
          &sanitize_attribution_item/1
        )

      exact =
        lock_exact_context!(
          project_id,
          merged_item.kind,
          merged_item.subject_key,
          merged_item.value_key,
          merged_item.evidence_key
        )

      cond do
        exact != nil and exact.state != "active" ->
          stale_ignored(exact.entry_id)

        exact != nil ->
          :retry

        true ->
          payload =
            build_entry_payload(
              merged_item.entry_id,
              obligation_id,
              merged_item.kind,
              merged_item.candidate,
              merged_item.source_refs,
              evidence_ts
            )

          replace_context_entries(
            targets,
            project_id,
            agent_id,
            merged_item,
            payload,
            item.evidence_key
          )
      end
    end
  end

  defp reinforce_follow_up_from_supersede!(
         fresh_active,
         fresh_target,
         item,
         obligation_id,
         evidence_ts
       ) do
    carry_targets =
      if fresh_target.kind == "follow_up" do
        [fresh_target, fresh_active]
      else
        check_provenance_conflicts!(item, [fresh_target, fresh_active])
        [fresh_active]
      end

    {merged_refs, merged_attribution} =
      TriageContextMerge.merge_follow_up_provenance!(
        item,
        carry_targets,
        &sanitize_attribution_item/1
      )

    next_payload =
      fresh_active.payload
      |> Map.put("source_refs", merged_refs)
      |> Map.put("source_attribution", merged_attribution)
      |> maybe_advance_evidence_ts(fresh_active, evidence_ts)

    changed? =
      next_payload["source_refs"] != fresh_active.payload["source_refs"] or
        next_payload["source_attribution"] != fresh_active.payload["source_attribution"] or
        next_payload["evidence_at_ms"] != fresh_active.payload["evidence_at_ms"] or
        next_payload["evidence_ts_explicit"] != fresh_active.payload["evidence_ts_explicit"]

    if changed? do
      Repo.query!(
        "UPDATE triage_context_entries SET payload = $2 WHERE entry_id = $1 AND state = 'active'",
        [fresh_active.entry_id, Map.put(next_payload, "last_obligation_id", obligation_id)]
      )

      "reinforced"
    else
      "duplicate"
    end
  end

  defp find_follow_up_supersede_replay_target(
         project_id,
         %{
           kind: "follow_up",
           value_key: value_key,
           evidence_key: evidence_key,
           source_refs: source_refs,
           supersedes_entry_id: supersedes_entry_id
         },
         {:ok, _} = evidence_ts,
         %{entry_id: active_id, value_key: value_key, payload: payload}
       ) do
    case find_superseded_by_entry_payload!(project_id, supersedes_entry_id, active_id) do
      {:ok, old_payload} ->
        old_target = %{entry_id: supersedes_entry_id, payload: old_payload}
        active_refs = List.wrap(payload["source_refs"])

        if old_payload["superseded_by_evidence_key"] == evidence_key and
             Enum.all?(source_refs, &(&1 in active_refs)) and
             can_supersede?(old_target, evidence_ts, supersedes_entry_id) do
          {:ok, old_target}
        else
          :no_match
        end

      :not_found ->
        :no_match
    end
  end

  defp find_follow_up_supersede_replay_target(_, _, _, _), do: :no_match

  defp find_superseded_by_entry_payload!(project_id, old_entry_id, active_entry_id) do
    sql =
      "SELECT payload FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 AND state = 'superseded' AND superseded_by = $3 AND payload->>'knowledge_scope' = 'project' LIMIT 1"

    case Repo.query(sql, [project_id, old_entry_id, active_entry_id]) do
      {:ok, %{rows: [[old_payload]]}} when is_map(old_payload) -> {:ok, old_payload}
      {:ok, %{rows: _}} -> :not_found
      {:error, _} -> Repo.rollback(:unavailable)
    end
  end

  defp handle_merge_entries(project_id, agent_id, obligation_id, item, locked_subjects) do
    TriageContextMerge.apply_merge(project_id, agent_id, obligation_id, item, locked_subjects, %{
      lock_active: &lock_active_context!/3,
      lock_exact: &lock_exact_context!/5,
      retired_watermark: &retired_evidence_watermark/1,
      retired_slot_conflict: &retired_slot_watermark_conflict!/4,
      active_watermark: &active_evidence_watermark/1,
      sanitize_attr: &sanitize_attribution_item/1,
      build_payload: &build_entry_payload/6,
      replace_entries: &replace_context_entries/5
    })
  end

  defp replace_context_entries(
         targets,
         project_id,
         agent_id,
         item,
         payload,
         source_evidence_key \\ nil
       ) do
    [primary | _] = list = List.wrap(targets)

    row =
      {item.entry_id, project_id, agent_id, item.kind, item.subject_key, item.value_key,
       item.evidence_key}

    case insert_row(row, "proposed", payload, item.next_check_at, "entry_id") do
      {:ok, %{rows: [[new_id]]}} ->
        target_ids = list |> Enum.map(& &1.entry_id) |> Enum.sort()

        Repo.query!(
          "UPDATE triage_context_entries SET state = 'superseded', superseded_by = $2, payload = CASE WHEN $3::text IS NULL THEN payload ELSE jsonb_set(payload, '{superseded_by_evidence_key}', to_jsonb($3::text), true) END, updated_at = statement_timestamp() WHERE entry_id = ANY($1::text[]) AND state = 'active'",
          [target_ids, new_id, source_evidence_key]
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
    sup_ids = for %{supersedes_entry_id: id} <- prepared, is_binary(id), do: id

    merge_ids =
      for %{merge_entry_ids: ids} <- prepared, is_list(ids), id <- ids, is_binary(id), do: id

    ids = Enum.uniq(sup_ids ++ merge_ids)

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
      "SELECT entry_id, kind, value_key, payload FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2 AND state = 'active' AND kind IN ('project_fact', 'decision', 'follow_up') AND payload->>'knowledge_scope' = 'project'"

    case Repo.query(sql, [project_id, entry_id]) do
      {:ok, %{rows: [[id, kind, vk, payload]]}} ->
        %{entry_id: id, kind: kind, value_key: vk, payload: payload}

      {:ok, %{rows: []}} ->
        nil

      {:error, _} ->
        Repo.rollback(:unavailable)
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
      "SELECT entry_id, kind, value_key, payload FROM triage_context_entries WHERE entry_id = ANY($1::text[]) AND state = 'active' ORDER BY entry_id FOR UPDATE"

    case Repo.query(sql, [Enum.sort([target_id, active_id])]) do
      {:ok, %{rows: rows}} when length(rows) == 2 ->
        by_id =
          Map.new(rows, fn [id, kind, vk, p] ->
            {id, %{entry_id: id, kind: kind, value_key: vk, payload: p}}
          end)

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
           SELECT entry_id, kind, value_key, payload, next_check_at
           FROM triage_context_entries
           WHERE entry_id = $1 AND state = 'active'
           FOR UPDATE
           """,
           [entry_id]
         ) do
      {:ok, %{rows: [[id, kind, value_key, payload, next]]}} ->
        %{entry_id: id, kind: kind, value_key: value_key, payload: payload, next_check_at: next}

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

  defp check_provenance_conflicts!(item, targets),
    do:
      TriageContextMerge.check_overlapping_provenance_conflicts!(
        item,
        targets,
        &sanitize_attribution_item/1
      )

  defp sort_attrs(attrs), do: Enum.sort_by(attrs || [], & &1["source_ref"])

  defp compute_reinforce_payload(active, item, obligation_id, evidence_ts) do
    old_refs = active.payload["source_refs"] || []
    new_refs = item.source_refs |> Enum.uniq() |> Enum.reject(&(&1 in old_refs)) |> Enum.sort()
    refs = Enum.take(old_refs ++ new_refs, 20)

    next_payload =
      active.payload
      |> Map.put("source_refs", refs)
      |> then(fn payload ->
        if item.kind == "follow_up" and is_list(item.candidate["source_attribution"]) do
          merged_attrs =
            TriageContextMerge.merge_attribution!(
              item,
              [active],
              refs,
              &sanitize_attribution_item/1
            )

          Map.put(payload, "source_attribution", merged_attrs)
        else
          merge_context_attribution(payload, item.candidate)
        end
      end)
      |> maybe_advance_evidence_ts(active, evidence_ts)

    changed? =
      next_payload["source_refs"] != old_refs or
        sort_attrs(next_payload["source_attribution"]) !=
          sort_attrs(active.payload["source_attribution"]) or
        next_payload["evidence_at_ms"] != active.payload["evidence_at_ms"] or
        next_payload["evidence_ts_explicit"] != active.payload["evidence_ts_explicit"]

    if changed? do
      {:update, Map.put(next_payload, "last_obligation_id", obligation_id)}
    else
      :noop
    end
  end

  defp apply_reinforce_update!(fresh, item, obligation_id, evidence_ts) do
    case compute_reinforce_payload(fresh, item, obligation_id, evidence_ts) do
      :noop ->
        "duplicate"

      {:update, payload} ->
        Repo.query!(
          "UPDATE triage_context_entries SET payload = $2 WHERE entry_id = $1 AND state = 'active'",
          [fresh.entry_id, payload]
        )

        "reinforced"
    end
  end

  defp reinforce_context(active, item, obligation_id, evidence_ts) do
    case compute_reinforce_payload(active, item, obligation_id, evidence_ts) do
      :noop ->
        %{"entry_id" => active.entry_id, "state" => "active", "disposition" => "duplicate"}

      {:update, _initial_payload} ->
        case lock_active_for_update!(active.entry_id) do
          nil ->
            :retry

          fresh ->
            if fresh.kind == "follow_up", do: check_provenance_conflicts!(item, [fresh])
            disp = apply_reinforce_update!(fresh, item, obligation_id, evidence_ts)
            %{"entry_id" => fresh.entry_id, "state" => "active", "disposition" => disp}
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
         updated_at,
         updated_at_dt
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
      updated_at: decimal_millis(updated_at),
      updated_at_dt: updated_at_dt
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
