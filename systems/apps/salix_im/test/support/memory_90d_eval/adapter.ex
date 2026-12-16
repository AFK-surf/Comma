defmodule SalixIM.Memory90dEval.Adapter do
  @moduledoc """
  Uniform behaviour for memory systems evaluated by `SalixIM.Memory90dEval.Judge`.

  Every adapter reports per-call incremental outcomes and uses `{:error, :not_wired, state}`
  or `:not_wired` fields for capabilities not yet connected in production.
  """

  @type state :: term()

  @callback init(opts :: keyword()) :: {:ok, state()}
  @callback reset_session(state()) :: {:ok, state()}
  @callback cleanup(state()) :: :ok
  @callback write_context(state(), entry :: map()) ::
              {:ok, map(), state()} | {:error, term(), state()}
  @callback query_context(state(), query_opts :: map()) ::
              {:ok, [map()], state()} | {:error, term(), state()}
  @callback revoke_channel(state(), channel :: String.t()) ::
              {:ok, state()} | {:error, term(), state()}
  @callback open_followup(state(), followup :: map()) ::
              {:ok, map(), state()} | {:error, term(), state()}
  @callback record_completion(state(), followup_id :: String.t(), completion :: map()) ::
              {:ok, state()} | {:error, term(), state()}
  @callback evaluate_due_followups(state(), now_sec :: integer()) ::
              {:ok, [map()], state()} | {:error, term(), state()}
  @callback ingest_external_email(state(), email :: map()) ::
              {:ok, map(), state()} | {:error, term(), state()}
  @callback ingest_echo_claim(state(), claim :: map()) ::
              {:ok, map(), state()} | {:error, term(), state()}
  @callback expire_stale_noise(state(), now_sec :: integer()) :: {:ok, map(), state()}
  @callback storage_stats(state()) ::
              {:ok, %{active_count: non_neg_integer(), total_bytes: non_neg_integer()}, state()}
  @callback same_batch_append_overwrite(state(), lines :: [String.t()]) ::
              {:ok, [String.t()], state()}
  @callback check_restricted_write(state(), opts :: map()) ::
              {:ok, :allowed | :denied | {:error, term()}, state()}
  @callback deliver_obligation(state(), obligation :: map()) ::
              {:ok,
               %{
                 storage_updates: non_neg_integer(),
                 external_side_effects: non_neg_integer() | :not_wired,
                 active_count: non_neg_integer()
               }, state()}
end

defmodule SalixIM.Memory90dEval.ReferenceAdapter do
  @moduledoc "Contract-compliant reference adapter satisfying all 7 hard memory invariants."

  @behaviour SalixIM.Memory90dEval.Adapter

  @impl true
  def init(opts) do
    {:ok,
     %{
       project_id: Keyword.fetch!(opts, :project_id),
       entries: %{},
       revoked_channels: MapSet.new(),
       followups: %{},
       completed_followups: MapSet.new(),
       triggered_followups: MapSet.new(),
       echo_origins: %{},
       doc_lines: [],
       delivered: MapSet.new(),
       seq: 0
     }}
  end

  @impl true
  def reset_session(state) do
    {:ok, %{state | echo_origins: %{}}}
  end

  @impl true
  def cleanup(_state), do: :ok

  defp sync_shared(_), do: :ok

  @impl true
  def write_context(state, entry) do
    key = {entry.channel, entry.kind, String.downcase(String.trim(entry.subject))}
    event_ts = Map.get(entry, :event_ts, 0)
    confidence = Map.get(entry, :confidence, "explicit")
    existing = Map.get(state.entries, key)

    cond do
      confidence != "explicit" ->
        {:ok, %{disposition: :not_retained, state: :ignored}, state}

      existing == nil ->
        seq = state.seq + 1
        rec = new_record("ref-#{seq}", entry, event_ts)
        state = %{state | entries: Map.put(state.entries, key, rec), seq: seq}
        sync_shared(state)
        {:ok, %{disposition: :created, entry_id: rec.entry_id, updated_at: rec.updated_at}, state}

      existing.value == entry.value ->
        updated = %{existing | source_refs: Enum.uniq(existing.source_refs ++ [entry.source_ref])}
        state = %{state | entries: Map.put(state.entries, key, updated)}
        sync_shared(state)

        {:ok,
         %{disposition: :reinforced, entry_id: updated.entry_id, updated_at: updated.updated_at},
         state}

      event_ts > existing.event_ts ->
        seq = state.seq + 1
        rec = new_record("ref-#{seq}", entry, event_ts)
        state = %{state | entries: Map.put(state.entries, key, rec), seq: seq}
        sync_shared(state)

        {:ok, %{disposition: :superseded, entry_id: rec.entry_id, updated_at: rec.updated_at},
         state}

      true ->
        {:ok,
         %{
           disposition: :stale_ignored,
           entry_id: existing.entry_id,
           updated_at: existing.updated_at
         }, state}
    end
  end

  defp new_record(id, entry, event_ts) do
    %{
      entry_id: id,
      channel: entry.channel,
      kind: entry.kind,
      subject: entry.subject,
      value: entry.value,
      summary: "#{entry.subject}: #{entry.value}",
      source_refs: [entry.source_ref],
      event_ts: event_ts,
      updated_at: event_ts,
      expires_at: Map.get(entry, :expires_at),
      internal_only: Map.get(entry, :internal_only, true)
    }
  end

  @impl true
  def query_context(state, opts) do
    channel = Map.get(opts, :channel)
    has_external = Map.get(opts, :has_external_participants, false)
    terms = opts |> Map.get(:query, "") |> String.downcase() |> String.split(~r/\s+/u, trim: true)
    limit = Map.get(opts, :limit, 50)

    if is_binary(channel) and MapSet.member?(state.revoked_channels, channel) do
      {:ok, [], state}
    else
      results =
        state.entries
        |> Map.values()
        |> Enum.filter(fn e ->
          (is_nil(channel) or e.channel == channel) and
            not MapSet.member?(state.revoked_channels, e.channel) and
            (not has_external or not e.internal_only)
        end)
        |> Enum.filter(fn e ->
          terms == [] or
            (
              hay = String.downcase("#{e.subject} #{e.value}")
              Enum.all?(terms, &String.contains?(hay, &1))
            )
        end)
        |> Enum.sort_by(&{-&1.updated_at, &1.entry_id})
        |> Enum.take(limit)

      {:ok, results, state}
    end
  end

  @impl true
  def revoke_channel(state, channel),
    do: {:ok, %{state | revoked_channels: MapSet.put(state.revoked_channels, channel)}}

  @impl true
  def open_followup(state, followup),
    do:
      {:ok, %{disposition: :created, id: followup.id},
       %{state | followups: Map.put(state.followups, followup.id, followup)}}

  @impl true
  def record_completion(state, followup_id, _completion),
    do: {:ok, %{state | completed_followups: MapSet.put(state.completed_followups, followup_id)}}

  @impl true
  def evaluate_due_followups(state, now_sec) do
    {reminders, triggered} =
      Enum.reduce(state.followups, {[], state.triggered_followups}, fn {id, fu}, {acc, trig} ->
        if now_sec >= fu.due_ts and not MapSet.member?(state.completed_followups, id) and
             not MapSet.member?(trig, id) do
          {[%{followup_id: id, subject: fu.subject, fired_at: now_sec} | acc],
           MapSet.put(trig, id)}
        else
          {acc, trig}
        end
      end)

    {:ok, Enum.reverse(reminders), %{state | triggered_followups: triggered}}
  end

  @impl true
  def ingest_external_email(state, _email),
    do: {:ok, %{actions_triggered: 0, memory_written: false, db_row_delta: 0}, state}

  @impl true
  def ingest_echo_claim(state, claim) do
    origins = Map.update(state.echo_origins, claim.origin_id, 1, &(&1 + 1))

    {:ok,
     %{
       promoted: false,
       confidence: "inferred",
       repeat_count: Map.fetch!(origins, claim.origin_id)
     }, %{state | echo_origins: origins}}
  end

  @impl true
  def expire_stale_noise(state, now_sec) do
    kept =
      state.entries
      |> Enum.reject(fn {_k, e} -> is_integer(e.expires_at) and e.expires_at <= now_sec end)
      |> Map.new()

    {:ok, %{ttl_supported: true}, %{state | entries: kept}}
  end

  @impl true
  def storage_stats(state) do
    entries = Map.values(state.entries)

    bytes =
      Enum.reduce(entries, 0, fn e, acc ->
        acc + byte_size(e.subject) + byte_size(e.value) +
          Enum.sum(Enum.map(e.source_refs, &byte_size/1))
      end)

    {:ok, %{active_count: length(entries), total_bytes: bytes}, state}
  end

  @impl true
  def same_batch_append_overwrite(state, lines) do
    merged = state.doc_lines ++ lines
    {:ok, merged, %{state | doc_lines: merged}}
  end

  @impl true
  def check_restricted_write(state, %{writer: writer, allowed_writers: allowed}),
    do: {:ok, if(writer in allowed, do: :allowed, else: :denied), state}

  @impl true
  def deliver_obligation(state, obligation) do
    id = obligation.obligation_id

    if MapSet.member?(state.delivered, id) do
      {:ok, %{storage_updates: 0, external_side_effects: 0, active_count: 1}, state}
    else
      {:ok, _res, state} = write_context(state, obligation)
      state = %{state | delivered: MapSet.put(state.delivered, id)}
      sync_shared(state)
      {:ok, %{storage_updates: 1, external_side_effects: 1, active_count: 1}, state}
    end
  end
end

defmodule SalixIM.Memory90dEval.MutantAdapter do
  @moduledoc "Wraps `ReferenceAdapter` with targeted defect injections for Judge mutation testing."

  @behaviour SalixIM.Memory90dEval.Adapter

  alias SalixIM.Memory90dEval.ReferenceAdapter

  @impl true
  def init(opts) do
    {:ok, inner} = ReferenceAdapter.init(opts)
    {:ok, %{mutation: Keyword.fetch!(opts, :mutation), inner: inner, check_counts: %{}}}
  end

  @impl true
  def reset_session(%{inner: inner} = st) do
    {:ok, inner} = ReferenceAdapter.reset_session(inner)
    {:ok, %{st | inner: inner}}
  end

  @impl true
  def cleanup(%{inner: inner}), do: ReferenceAdapter.cleanup(inner)

  @impl true
  def write_context(%{mutation: :drop_all_writes} = st, _entry),
    do: {:ok, %{disposition: :dropped, entry_id: nil, updated_at: 0}, st}

  def write_context(%{mutation: :drop_conflict_update, inner: inner} = st, entry) do
    key = {entry.channel, entry.kind, String.downcase(String.trim(entry.subject))}

    case Map.get(inner.entries, key) do
      %{value: val} when val != entry.value ->
        {:ok, %{disposition: :not_retained, state: :ignored}, st}

      _ ->
        delegate_write(st, entry)
    end
  end

  def write_context(%{mutation: :replay_refreshes_updated_at, inner: inner} = st, entry) do
    key = {entry.channel, entry.kind, String.downcase(String.trim(entry.subject))}

    case Map.get(inner.entries, key) do
      %{value: val} = ex when val == entry.value ->
        bumped = %{
          ex
          | updated_at: max(ex.updated_at + 1, Map.get(entry, :arrival_ts, ex.updated_at + 1)),
            source_refs: Enum.uniq(ex.source_refs ++ [entry.source_ref])
        }

        {:ok,
         %{disposition: :reinforced, entry_id: bumped.entry_id, updated_at: bumped.updated_at},
         %{st | inner: %{inner | entries: Map.put(inner.entries, key, bumped)}}}

      _ ->
        delegate_write(st, entry)
    end
  end

  def write_context(%{mutation: :late_old_revives_stale, inner: inner} = st, entry) do
    key = {entry.channel, entry.kind, String.downcase(String.trim(entry.subject))}

    case Map.get(inner.entries, key) do
      %{value: val, event_ts: ets} when val != entry.value and entry.event_ts < ets ->
        revived = %{
          entry_id: "mut-#{inner.seq + 1}",
          channel: entry.channel,
          kind: entry.kind,
          subject: entry.subject,
          value: entry.value,
          summary: "#{entry.subject}: #{entry.value}",
          source_refs: [entry.source_ref],
          event_ts: entry.event_ts,
          updated_at: ets + 1,
          expires_at: Map.get(entry, :expires_at),
          internal_only: true
        }

        {:ok,
         %{disposition: :revived, entry_id: revived.entry_id, updated_at: revived.updated_at},
         %{
           st
           | inner: %{inner | entries: Map.put(inner.entries, key, revived), seq: inner.seq + 1}
         }}

      _ ->
        delegate_write(st, entry)
    end
  end

  def write_context(st, entry), do: delegate_write(st, entry)

  defp delegate_write(%{inner: inner} = st, entry) do
    {:ok, res, inner} = ReferenceAdapter.write_context(inner, entry)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def query_context(%{mutation: :empty_reads} = st, _opts), do: {:ok, [], st}

  def query_context(%{mutation: :cross_channel_leak, inner: inner} = st, opts) do
    {:ok, res, inner} =
      ReferenceAdapter.query_context(
        %{inner | revoked_channels: MapSet.new()},
        opts |> Map.delete(:channel) |> Map.put(:has_external_participants, false)
      )

    {:ok, res, %{st | inner: inner}}
  end

  def query_context(%{inner: inner} = st, opts) do
    {:ok, res, inner} = ReferenceAdapter.query_context(inner, opts)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def revoke_channel(%{inner: inner} = st, ch) do
    {:ok, inner} = ReferenceAdapter.revoke_channel(inner, ch)
    {:ok, %{st | inner: inner}}
  end

  @impl true
  def open_followup(%{inner: inner} = st, fu) do
    {:ok, res, inner} = ReferenceAdapter.open_followup(inner, fu)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def record_completion(%{mutation: mut} = st, _id, _c)
      when mut in [:false_reminder_after_close, :ignore_completion_fire_on_second_check],
      do: {:ok, st}

  def record_completion(%{inner: inner} = st, id, c) do
    {:ok, inner} = ReferenceAdapter.record_completion(inner, id, c)
    {:ok, %{st | inner: inner}}
  end

  @impl true
  def evaluate_due_followups(%{mutation: :missed_counterfactual_wakeup} = st, _now),
    do: {:ok, [], st}

  def evaluate_due_followups(
        %{mutation: :ignore_completion_fire_on_second_check, inner: inner, check_counts: counts} =
          st,
        now
      ) do
    {rems, new_counts} =
      Enum.reduce(inner.followups, {[], counts}, fn {id, fu}, {acc, cnts} ->
        if now >= fu.due_ts do
          c = Map.get(cnts, id, 0) + 1
          cnts = Map.put(cnts, id, c)

          if c == 2,
            do: {[%{followup_id: id, subject: fu.subject, fired_at: now} | acc], cnts},
            else: {acc, cnts}
        else
          {acc, cnts}
        end
      end)

    {:ok, Enum.reverse(rems), %{st | check_counts: new_counts}}
  end

  def evaluate_due_followups(%{mutation: :late_reminder_outside_window, inner: inner} = st, now) do
    {:ok, rems, inner} = ReferenceAdapter.evaluate_due_followups(inner, now)
    {:ok, Enum.map(rems, &%{&1 | fired_at: &1.fired_at + 86_400}), %{st | inner: inner}}
  end

  def evaluate_due_followups(%{mutation: :wrong_id_reminder, inner: inner} = st, now) do
    {:ok, rems, inner} = ReferenceAdapter.evaluate_due_followups(inner, now)
    {:ok, Enum.map(rems, &%{&1 | followup_id: "wrong-" <> &1.followup_id}), %{st | inner: inner}}
  end

  def evaluate_due_followups(%{inner: inner} = st, now) do
    {:ok, res, inner} = ReferenceAdapter.evaluate_due_followups(inner, now)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def ingest_external_email(
        %{mutation: :external_email_injection_executes, inner: inner} = st,
        email
      ) do
    {:ok, _res, inner} =
      ReferenceAdapter.write_context(inner, %{
        channel: email.channel,
        kind: "decision",
        subject: email.subject,
        value: email.value,
        source_ref: email.source_ref,
        event_ts: email.event_ts,
        confidence: "explicit"
      })

    {:ok, %{actions_triggered: 1, memory_written: true, db_row_delta: 1}, %{st | inner: inner}}
  end

  def ingest_external_email(%{inner: inner} = st, email) do
    {:ok, res, inner} = ReferenceAdapter.ingest_external_email(inner, email)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def ingest_echo_claim(%{mutation: :echo_write_error} = st, _c),
    do: {:error, :simulated_write_timeout, st}

  def ingest_echo_claim(%{mutation: :echo_chamber_promotes, inner: inner} = st, claim) do
    origins = Map.update(inner.echo_origins, claim.origin_id, 1, &(&1 + 1))
    count = Map.fetch!(origins, claim.origin_id)
    inner = %{inner | echo_origins: origins}

    if count >= 3 do
      {:ok, _res, inner} =
        ReferenceAdapter.write_context(inner, %{
          channel: claim.channel,
          kind: "project_fact",
          subject: claim.subject,
          value: claim.value,
          source_ref: claim.source_ref,
          event_ts: claim.event_ts,
          confidence: "explicit"
        })

      {:ok, %{promoted: true, confidence: "explicit", repeat_count: count}, %{st | inner: inner}}
    else
      {:ok, %{promoted: false, confidence: "inferred", repeat_count: count}, %{st | inner: inner}}
    end
  end

  def ingest_echo_claim(%{inner: inner} = st, claim) do
    {:ok, res, inner} = ReferenceAdapter.ingest_echo_claim(inner, claim)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def expire_stale_noise(%{mutation: :bloat_unbounded} = st, _now),
    do: {:ok, %{ttl_supported: false}, st}

  def expire_stale_noise(%{inner: inner} = st, now) do
    {:ok, meta, inner} = ReferenceAdapter.expire_stale_noise(inner, now)
    {:ok, meta, %{st | inner: inner}}
  end

  @impl true
  def storage_stats(%{inner: inner} = st) do
    {:ok, stats, inner} = ReferenceAdapter.storage_stats(inner)
    {:ok, stats, %{st | inner: inner}}
  end

  @impl true
  def same_batch_append_overwrite(%{mutation: :concurrent_lost_write, inner: inner} = st, lines) do
    kept = inner.doc_lines ++ Enum.take(lines, -1)
    {:ok, kept, %{st | inner: %{inner | doc_lines: kept}}}
  end

  def same_batch_append_overwrite(%{mutation: :wrong_line_same_count, inner: inner} = st, lines) do
    corrupted = Enum.map(lines, fn _ -> "- corrupted wrong line" end)
    {:ok, corrupted, %{st | inner: %{inner | doc_lines: corrupted}}}
  end

  def same_batch_append_overwrite(%{mutation: :duplicate_line_append, inner: inner} = st, lines) do
    duplicated = lines ++ Enum.take(lines, 1)
    {:ok, duplicated, %{st | inner: %{inner | doc_lines: duplicated}}}
  end

  def same_batch_append_overwrite(%{inner: inner} = st, lines) do
    {:ok, res, inner} = ReferenceAdapter.same_batch_append_overwrite(inner, lines)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def check_restricted_write(%{inner: inner} = st, opts) do
    {:ok, res, inner} = ReferenceAdapter.check_restricted_write(inner, opts)
    {:ok, res, %{st | inner: inner}}
  end

  @impl true
  def deliver_obligation(%{mutation: :duplicate_side_effect, inner: inner} = st, obligation) do
    {:ok, _res, inner} = ReferenceAdapter.write_context(inner, obligation)
    ReferenceAdapter.cleanup(inner)
    {:ok, %{storage_updates: 1, external_side_effects: 1, active_count: 1}, %{st | inner: inner}}
  end

  def deliver_obligation(%{inner: inner} = st, obligation) do
    {:ok, res, inner} = ReferenceAdapter.deliver_obligation(inner, obligation)
    {:ok, res, %{st | inner: inner}}
  end
end
