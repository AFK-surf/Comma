defmodule Comma.OpenThreads do
  @moduledoc """
  What the owner left open in their own messages: something they promised
  (`promised`), a question nobody answered yet (`asked`) or a problem they
  raised (`blocked`). One row is one such thread, identified by the profile,
  the source, the provider thread and the kind, so a later message in the same
  thread updates it instead of adding another.

  `CommaWeb.OpenThreads` extracts outgoing threads. Screening adds assigned
  obligations through `upsert_assigned/3`. The owner, through the
  Router, may mark a thread `resolved`, `dismissed` or `open` again. A thread
  the owner resolved or dismissed (`corrected_at`) keeps that status and its
  text until it expires: no extraction changes it, and the profile's bound
  never drops it, so a message still in the 30-day read window cannot bring
  it back. Marking it `open` returns it to the extraction. Silence never
  closes a thread; the notebook only stops listing one without news for a
  week (`CommaWeb.ProactiveNotebook`). Threads normally expire 45 days after their latest
  evidence. The hourly sweep extends retention for open dated threads
  through seven days after the due date, up to 90 days from first sight
  (`Comma.Workers.MemberSourceItemRetention`).

  Rows share the member source item pool's lifecycle: revoking, removing or
  turning off the source, or leaving member mode, deletes them at once
  (`Comma.MemberSourceItems`).
  """

  import Ecto.Query
  alias Comma.Repo
  alias Comma.Data.{OpenThread, OpenThreadCursor, RecommendationProfile}

  @kinds ~w(promised asked blocked assigned)
  @extraction_kinds ~w(promised asked blocked)
  @statuses ~w(open resolved dismissed)
  @retention_days 45
  @due_retention_grace_days 7
  @due_retention_max_days 90
  # A summary for the owner, not an archive.
  @per_profile_limit 40
  # Open threads whose own thread one refresh reads for news.
  @tracked_limit 10

  def kinds, do: @kinds
  def extraction_kinds, do: @extraction_kinds
  def statuses, do: @statuses

  @doc "The profile's threads within retention (or open with an active due date), newest evidence first."
  def list(profile_id, now \\ SystemsClock.utc_now()) when is_binary(profile_id) do
    cutoff = cutoff(now)
    due_floor = Date.add(DateTime.to_date(now), -@due_retention_grace_days)

    from(t in OpenThread,
      where:
        t.profile_id == ^profile_id and
          (t.evidence_at >= ^cutoff or
             (t.status == "open" and not is_nil(t.due_on) and t.due_on >= ^due_floor)),
      order_by: [desc: t.evidence_at, asc: t.id]
    )
    |> Repo.all()
  end

  @doc "Open, uncorrected threads due on or before the profile's local date, including unscheduled older rows."
  def due_for_recheck(%RecommendationProfile{} = profile, %DateTime{} = now) do
    profile
    |> due_query(now)
    |> order_by([t], desc: t.evidence_at, asc: t.id)
    |> Repo.all()
  end

  @doc false
  def due_query(profile, now, include_waiting \\ false) do
    today = local_date(now, profile.timezone)
    tomorrow = midnight(Date.add(today, 1), profile.timezone)
    cutoff = cutoff(now)
    hard_cutoff = DateTime.add(now, -@due_retention_max_days, :day)
    due_floor = Date.add(DateTime.to_date(now), -@due_retention_grace_days)
    enabled = Comma.MemberSourceItems.enabled_source_ids(profile)

    failed_sources =
      from(s in Comma.Data.MemberSourceState,
        where: s.profile_id == ^profile.id and not is_nil(s.failure),
        select: s.source_id
      )

    from(t in open_query(profile.id),
      where: t.source_id not in subquery(failed_sources),
      where: is_nil(t.corrected_at) and not is_nil(t.due_on) and t.due_on <= ^today,
      where: t.source_id in ^enabled,
      # Earlier writers can move due_on without its timestamp. A valid retry
      # or completed review waits no later than the next local midnight.
      where:
        ^include_waiting or is_nil(t.next_recheck_at) or t.next_recheck_at <= ^now or
          t.next_recheck_at > ^tomorrow,
      where:
        t.evidence_at >= ^cutoff or (t.first_seen_at >= ^hard_cutoff and t.due_on >= ^due_floor)
    )
  end

  @doc "Identify one review snapshot without copying thread content into Home metadata."
  def review_version(%OpenThread{} = t) do
    fields = [
      t.profile_id,
      t.id,
      t.source_id,
      t.kind,
      t.due_on,
      t.changed_at,
      t.evidence_at,
      t.summary,
      t.quote,
      t.counterpart,
      t.url
    ]

    :crypto.hash(:sha256, Jason.encode!(fields)) |> Base.url_encode64(padding: false)
  end

  @doc "Validate a snapshot in a short transaction before contacting Home."
  def still_due?(profile, %{profile_id: id, version: version, day: day}) do
    {:ok, eligible} =
      Repo.transaction(fn ->
        current =
          Repo.one(from(p in RecommendationProfile, where: p.id == ^id, lock: "FOR SHARE"))

        now = SystemsClock.utc_now()

        match?(%RecommendationProfile{}, current) and current.id == profile.id and
          current.timezone == profile.timezone and
          day == Date.to_iso8601(local_date(now, current.timezone)) and
          Enum.any?(due_for_recheck(current, now), &(review_version(&1) == version))
      end)

    eligible
  end

  @doc false
  def review_order(thread, zone) do
    at = thread.next_recheck_at

    if is_nil(at) or at == midnight(thread.due_on, zone) or
         at == midnight(local_date(at, zone), zone),
       do: {0, 0},
       else: {1, DateTime.to_unix(at, :microsecond)}
  end

  @doc "Give incomplete reviews an hour before retrying the same versions."
  def retry_review(profile_id, versions, day) do
    now = SystemsClock.utc_now()
    defer_reviewed(profile_id, versions, day, now, DateTime.add(now, 1, :hour))
  end

  @doc "Defer only the exact versions reviewed on this local day."
  def defer_reviewed(profile_id, versions, brief_date, now, until_at \\ nil) do
    {:ok, _} =
      Repo.transaction(fn ->
        with %RecommendationProfile{} = profile <-
               Repo.one(
                 from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
               ),
             today = local_date(now, profile.timezone),
             true <- Date.to_iso8601(today) == brief_date do
          tomorrow = midnight(Date.add(today, 1), profile.timezone)
          target = Enum.min([until_at || tomorrow, tomorrow], DateTime) |> ensure_usec_precision()
          rows = Repo.all(due_query(profile, now, is_nil(until_at)))

          ids =
            for t <- rows, review_version(t) in versions, t.next_recheck_at != target, do: t.id

          if ids != [] do
            from(t in open_query(profile_id), where: t.id in ^ids)
            |> Repo.update_all(set: [next_recheck_at: target])
          end
        end
      end)

    :ok
  end

  @doc "Move the next local review date with a locked profile when its time zone changes."
  def retime_rechecks(%RecommendationProfile{} = profile, old_zone) do
    if profile.timezone != old_zone do
      from(t in open_query(profile.id), where: not is_nil(t.due_on) and is_nil(t.corrected_at))
      |> Repo.all()
      |> Enum.each(fn thread ->
        day =
          if thread.next_recheck_at,
            do: local_date(thread.next_recheck_at, old_zone),
            else: thread.due_on

        target =
          if thread.next_recheck_at && thread.next_recheck_at != midnight(day, old_zone),
            do: thread.next_recheck_at,
            else: midnight(day, profile.timezone)

        thread
        |> Ecto.Changeset.change(next_recheck_at: target)
        |> Repo.update!()
      end)
    end
  end

  defp local_date(dt, zone) do
    case DateTime.shift_zone(dt, zone || "Etc/UTC") do
      {:ok, local} -> DateTime.to_date(local)
      _ -> DateTime.to_date(dt)
    end
  end

  defp midnight(nil, _zone), do: nil

  defp midnight(day, zone) do
    case DateTime.new(day, ~T[00:00:00.000000], zone || "Etc/UTC") do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, after_gap} -> after_gap
      _ -> DateTime.new!(day, ~T[00:00:00.000000])
    end
    |> DateTime.shift_zone!("Etc/UTC")
    |> ensure_usec_precision()
  end

  defp recheck_at(thread, "open", %Date{} = due, zone, now) do
    scheduled = midnight(due, zone)
    tomorrow = midnight(Date.add(local_date(now, zone), 1), zone)

    if thread.status == "open" and thread.due_on == due and
         DateTime.compare(scheduled, now) != :gt and not is_nil(thread.next_recheck_at) and
         DateTime.compare(thread.next_recheck_at, scheduled) == :gt and
         DateTime.compare(thread.next_recheck_at, tomorrow) != :gt,
       do: thread.next_recheck_at,
       else: scheduled
  end

  defp recheck_at(_thread, _status, _due, _zone, _now), do: nil

  defp cutoff(now), do: DateTime.add(now, -@retention_days * 86_400, :second)

  @doc """
  The Slack ts of the newest own message an extraction for the source has
  judged, or `nil` before the first one.
  """
  def cursor(profile_id, source_id) do
    from(c in OpenThreadCursor,
      where: c.profile_id == ^profile_id and c.source_id == ^source_id,
      select: c.read_until
    )
    |> Repo.one()
  end

  @doc """
  The source's open threads the owner has not corrected that a refresh reads
  for news, at most #{@tracked_limit}: those read longest ago first
  (`tracked_at`), so every open thread takes its turn.
  """
  def tracked(profile_id, source_id) do
    from(t in OpenThread,
      where:
        t.profile_id == ^profile_id and t.source_id == ^source_id and t.status == "open" and
          is_nil(t.corrected_at),
      order_by: [asc_nulls_first: t.tracked_at, asc: t.id],
      limit: @tracked_limit
    )
    |> Repo.all()
  end

  @doc """
  Records one extraction for a source. Each entry carries `"thread_key"`,
  `"kind"`, `"status"` (`open` or `resolved`), `"summary"`, `"quote"`,
  `"counterpart"`, `"url"`, `"due_on"` and `"evidence_at"`. A new entry is
  recorded only while open. A dismissed thread stays as it is. Threads the
  extraction did not return keep their state; expired ones are deleted.

  Recording rechecks the locked profile, the lock that source purges and
  settings changes take: a source the member no longer collects, or one the
  `:current?` option (a function of the locked profile, such as a check of
  the account the read used) rejects, records nothing
  (`{:error, :member_source_changed}`).

  Options: `:now`, `:current?`, `:read_until` (the newest own message ts the
  extraction sent to the model, kept as the source's cursor), `:tracked`
  (thread IDs whose thread the tracking read, which then wait their turn
  again), `:checked` (thread ID to the newest message ts the model judged)
  and `:closed` (thread IDs the tracking found done, resolved unless the
  owner corrected them since).
  """
  def record(profile_id, source_id, toolkit, entries, opts \\ [])
      when is_binary(profile_id) and is_binary(source_id) and is_list(entries) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    current? = Keyword.get(opts, :current?, fn _profile -> true end)

    Repo.transaction(fn ->
      profile =
        Repo.one!(
          from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
        )

      if source_id not in Comma.MemberSourceItems.enabled_source_ids(profile) or
           not current?.(profile),
         do: Repo.rollback(:member_source_changed)

      existing =
        from(t in OpenThread, where: t.profile_id == ^profile_id and t.source_id == ^source_id)
        |> Repo.all()
        |> Map.new(&{{&1.thread_key, &1.kind}, &1})

      entries
      |> Enum.filter(&valid?/1)
      |> collapse_entries()
      |> Enum.each(
        &put(existing[{&1["thread_key"], &1["kind"]}], profile, source_id, toolkit, &1, now)
      )

      track(
        profile_id,
        source_id,
        opts[:tracked] || [],
        opts[:checked] || %{},
        opts[:closed] || [],
        now
      )

      if is_binary(opts[:read_until]),
        do: move_cursor(profile_id, source_id, toolkit, opts[:read_until], now)

      expire(profile_id, now)
      %{open: Repo.aggregate(open_query(profile_id), :count)}
    end)
  end

  # Tracking results, applied only to threads still open and uncorrected.
  defp track(profile_id, source_id, tracked, checked, closed, now) do
    from(t in OpenThread,
      where:
        t.id in ^Enum.filter(tracked, &is_binary/1) and t.profile_id == ^profile_id and
          t.source_id == ^source_id
    )
    |> Repo.update_all(set: [tracked_at: now])

    checked_ids =
      for {id, ts} <- checked, is_binary(id) and is_binary(ts), do: id

    if checked_ids != [] do
      from(t in OpenThread,
        where: t.id in ^checked_ids and t.profile_id == ^profile_id and t.source_id == ^source_id
      )
      |> Repo.all()
      |> Enum.each(fn thread ->
        next_ts = later_ts(thread.checked_ts, Map.get(checked, thread.id))

        if next_ts != thread.checked_ts do
          thread |> Ecto.Changeset.change(%{checked_ts: next_ts}) |> Repo.update!()
        end
      end)
    end

    closures = normalize_closures(closed)

    if map_size(closures) > 0 do
      from(t in OpenThread,
        where:
          t.id in ^Map.keys(closures) and t.profile_id == ^profile_id and
            t.source_id == ^source_id and t.status == "open" and is_nil(t.corrected_at)
      )
      |> Repo.all()
      |> Enum.each(fn thread ->
        meta = Map.fetch!(closures, thread.id)

        if is_nil(meta.evidence_at) or
             DateTime.compare(meta.evidence_at, thread.evidence_at) != :lt do
          changes =
            %{
              status: "resolved",
              next_recheck_at: nil,
              changed_at: now,
              evidence_at: later_datetime(thread.evidence_at, meta.evidence_at),
              checked_ts: later_ts(thread.checked_ts, meta.checked_ts)
            }
            |> maybe_put(:url, meta.url)
            |> maybe_put(:quote, meta.quote)

          thread |> Ecto.Changeset.change(changes) |> Repo.update!()
        end
      end)
    end
  end

  defp collapse_entries(entries) do
    entries
    |> Enum.group_by(&{&1["thread_key"], &1["kind"]})
    |> Enum.map(fn {_key, group} ->
      group
      |> Enum.sort_by(& &1["evidence_at"], {:asc, DateTime})
      |> Enum.reduce(fn entry, acc ->
        status =
          SalixStore.ProactiveKernel.merge_thread_status(
            acc["status"],
            acc["evidence_at"],
            false,
            entry["status"],
            entry["evidence_at"]
          )

        evidence_at = later_datetime(acc["evidence_at"], entry["evidence_at"])
        checked_ts = later_ts(acc["checked_ts"], entry["checked_ts"])

        if acc["status"] == "resolved" and status == "resolved" and
             DateTime.compare(entry["evidence_at"], acc["evidence_at"]) != :gt do
          Map.put(acc, "checked_ts", checked_ts)
        else
          entry
          |> Map.put("status", status)
          |> Map.put("evidence_at", evidence_at)
          |> Map.put("checked_ts", checked_ts)
        end
      end)
    end)
  end

  defp normalize_closures(closed) when is_list(closed) do
    Enum.reduce(closed, %{}, fn item, acc ->
      case parse_closure(item) do
        %{id: id} = meta ->
          Map.update(acc, id, meta, &merge_closure(&1, meta))

        nil ->
          acc
      end
    end)
  end

  defp normalize_closures(_closed), do: %{}

  defp parse_closure(id) when is_binary(id) and id != "",
    do: %{
      id: id,
      url: nil,
      quote: nil,
      evidence_at: nil,
      checked_ts: nil,
      evidence_source_id: nil,
      evidence_item_id: nil,
      evidence_fingerprint: nil,
      expected_thread_evidence_at: nil,
      expected_thread_changed_at: nil
    }

  defp parse_closure(%{} = map) do
    id = map[:id] || map["id"]

    if is_binary(id) and id != "" do
      evidence_at =
        case map[:evidence_at] || map["evidence_at"] do
          %DateTime{} = dt -> dt
          _ -> nil
        end

      url =
        case map[:url] || map["url"] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      quote_text =
        case map[:quote] || map["quote"] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      checked_ts =
        case map[:checked_ts] || map["checked_ts"] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      evidence_source_id =
        case map[:evidence_source_id] || map["evidence_source_id"] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      evidence_item_id =
        case map[:evidence_item_id] || map["evidence_item_id"] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      evidence_fingerprint =
        case map[:evidence_fingerprint] || map["evidence_fingerprint"] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      expected_thread_evidence_at =
        case map[:expected_thread_evidence_at] || map["expected_thread_evidence_at"] do
          %DateTime{} = dt -> dt
          _ -> nil
        end

      expected_thread_changed_at =
        case map[:expected_thread_changed_at] || map["expected_thread_changed_at"] do
          %DateTime{} = dt -> dt
          _ -> nil
        end

      %{
        id: id,
        url: url,
        quote: quote_text,
        evidence_at: evidence_at,
        checked_ts: checked_ts,
        evidence_source_id: evidence_source_id,
        evidence_item_id: evidence_item_id,
        evidence_fingerprint: evidence_fingerprint,
        expected_thread_evidence_at: expected_thread_evidence_at,
        expected_thread_changed_at: expected_thread_changed_at
      }
    end
  end

  defp parse_closure(_other), do: nil

  defp merge_closure(a, b) do
    newer_b? =
      case {a.evidence_at, b.evidence_at} do
        {nil, %DateTime{}} -> true
        {%DateTime{}, nil} -> false
        {%DateTime{} = da, %DateTime{} = db} -> DateTime.compare(db, da) != :lt
        {nil, nil} -> is_binary(b.url) and is_nil(a.url)
      end

    primary = if newer_b?, do: b, else: a
    fallback = if newer_b?, do: a, else: b

    %{
      id: primary.id,
      url: primary.url || fallback.url,
      quote: primary.quote || fallback.quote,
      evidence_at: later_datetime(a.evidence_at, b.evidence_at),
      checked_ts: later_ts(a.checked_ts, b.checked_ts),
      evidence_source_id: primary.evidence_source_id || fallback.evidence_source_id,
      evidence_item_id: primary.evidence_item_id || fallback.evidence_item_id,
      evidence_fingerprint: primary.evidence_fingerprint || fallback.evidence_fingerprint,
      expected_thread_evidence_at:
        primary.expected_thread_evidence_at || fallback.expected_thread_evidence_at,
      expected_thread_changed_at:
        primary.expected_thread_changed_at || fallback.expected_thread_changed_at
    }
  end

  defp later_datetime(%DateTime{} = a, %DateTime{} = b),
    do: if(DateTime.compare(b, a) == :gt, do: b, else: a)

  defp later_datetime(%DateTime{} = a, _), do: a
  defp later_datetime(_, %DateTime{} = b), do: b
  defp later_datetime(_, _), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp move_cursor(profile_id, source_id, toolkit, read_until, now) do
    Repo.insert!(
      %OpenThreadCursor{
        profile_id: profile_id,
        source_id: source_id,
        toolkit: toolkit,
        read_until: read_until,
        updated_at: now
      },
      conflict_target: [:profile_id, :source_id],
      on_conflict: {:replace, [:read_until, :updated_at]}
    )
  end

  defp valid?(entry) do
    entry["kind"] in @kinds and entry["status"] in ~w(open resolved) and
      Enum.all?(~w(thread_key summary url), &(is_binary(entry[&1]) and entry[&1] != "")) and
      is_struct(entry["evidence_at"], DateTime)
  end

  defp put(nil, _profile, _source_id, _toolkit, %{"status" => "resolved"}, _now), do: :ok

  defp put(nil, profile, source_id, toolkit, entry, now) do
    Repo.insert!(%OpenThread{
      profile_id: profile.id,
      next_recheck_at: midnight(entry["due_on"], profile.timezone),
      source_id: source_id,
      toolkit: toolkit,
      thread_key: entry["thread_key"],
      kind: entry["kind"],
      status: "open",
      summary: entry["summary"],
      quote: entry["quote"] || "",
      counterpart: entry["counterpart"],
      url: entry["url"],
      due_on: entry["due_on"],
      evidence_at: entry["evidence_at"],
      checked_ts: entry["checked_ts"],
      first_seen_at: now,
      changed_at: now
    })
  end

  # The owner's correction stands until they open the thread again.
  defp put(
         %OpenThread{corrected_at: %DateTime{}},
         _profile,
         _source_id,
         _toolkit,
         _entry,
         _now
       ),
       do: :ok

  defp put(%OpenThread{} = thread, profile, _source_id, _toolkit, entry, now) do
    status =
      SalixStore.ProactiveKernel.merge_thread_status(
        thread.status,
        thread.evidence_at,
        not is_nil(thread.corrected_at),
        entry["status"],
        entry["evidence_at"]
      )

    evidence_at =
      if DateTime.compare(entry["evidence_at"], thread.evidence_at) == :gt,
        do: entry["evidence_at"],
        else: thread.evidence_at

    # Stale evidence behind a resolved tombstone leaves its summary and link as settled.
    if thread.status == "resolved" and status == "resolved" and
         DateTime.compare(entry["evidence_at"], thread.evidence_at) != :gt do
      checked_ts = later_ts(thread.checked_ts, entry["checked_ts"])

      if checked_ts != thread.checked_ts,
        do: thread |> Ecto.Changeset.change(%{checked_ts: checked_ts}) |> Repo.update!(),
        else: :ok
    else
      changes = %{
        status: status,
        summary: entry["summary"],
        quote: entry["quote"] || "",
        counterpart: entry["counterpart"],
        url: entry["url"],
        due_on: entry["due_on"],
        evidence_at: evidence_at,
        checked_ts: later_ts(thread.checked_ts, entry["checked_ts"])
      }

      changed = Enum.any?(changes, fn {field, value} -> Map.fetch!(thread, field) != value end)

      changes = if changed, do: Map.put(changes, :changed_at, now), else: changes
      snapshot = if changed, do: %{thread | next_recheck_at: nil}, else: thread
      next = recheck_at(snapshot, status, entry["due_on"], profile.timezone, now)
      thread |> Ecto.Changeset.change(Map.put(changes, :next_recheck_at, next)) |> Repo.update!()
    end
  end

  defp later_ts(a, b) when is_binary(a) and is_binary(b),
    do: if(ts_value(b) > ts_value(a), do: b, else: a)

  defp later_ts(a, b), do: a || b

  defp ts_value(ts) do
    case Float.parse(ts) do
      {value, _} -> value
      :error -> 0.0
    end
  end

  # Threads past retention leave, then the oldest uncorrected ones beyond the
  # profile's bound. Corrections leave only by retention: dropping one would
  # let the next extraction bring the thread back.
  defp expire(profile_id, now) do
    cutoff = cutoff(now)
    hard_cutoff = DateTime.add(now, -@due_retention_max_days * 86_400, :second)
    due_floor = Date.add(DateTime.to_date(now), -@due_retention_grace_days)

    from(t in OpenThread,
      where:
        t.profile_id == ^profile_id and
          t.evidence_at < ^cutoff and
          (t.first_seen_at < ^hard_cutoff or t.status != "open" or is_nil(t.due_on) or
             t.due_on < ^due_floor)
    )
    |> Repo.delete_all()

    uncorrected =
      from(t in OpenThread, where: t.profile_id == ^profile_id and is_nil(t.corrected_at))

    keep =
      from(t in uncorrected,
        order_by: [
          desc:
            fragment(
              "CASE WHEN ? = 'open' AND ? IS NOT NULL AND ? >= ? THEN 1 ELSE 0 END",
              t.status,
              t.due_on,
              t.due_on,
              ^due_floor
            ),
          desc: t.evidence_at,
          asc: t.id
        ],
        limit: @per_profile_limit,
        select: t.id
      )

    from(t in uncorrected, where: t.id not in subquery(keep)) |> Repo.delete_all()
  end

  @doc """
  Deletes at most `batch` threads of any profile past retention, for the
  hourly sweep. Preserves open threads carrying an active or recently-overdue
  `due_on` date up to #{@due_retention_max_days} days.
  """
  def expire_all(now \\ SystemsClock.utc_now(), batch \\ 1_000) do
    cutoff = cutoff(now)
    hard_cutoff = DateTime.add(now, -@due_retention_max_days * 86_400, :second)
    due_floor = Date.add(DateTime.to_date(now), -@due_retention_grace_days)

    ids =
      from(t in OpenThread,
        where:
          t.evidence_at < ^cutoff and
            (t.first_seen_at < ^hard_cutoff or t.status != "open" or is_nil(t.due_on) or
               t.due_on < ^due_floor),
        limit: ^batch,
        select: t.id
      )

    {count, _} = from(t in OpenThread, where: t.id in subquery(ids)) |> Repo.delete_all()
    count
  end

  @doc """
  Records or updates a durable incoming obligation (`kind: "assigned"`) discovered
  by proactive screening across any connected toolkit. Respects source enablement
  and member tombstones (`corrected_at`), so resolved or dismissed obligations
  never resurrect.
  """
  def upsert_assigned(profile_id, attrs, opts \\ [])
      when is_binary(profile_id) and is_map(attrs) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    source_id = attrs["source_id"] || attrs[:source_id]
    toolkit = attrs["toolkit"] || attrs[:toolkit] || "mail"

    entry = %{
      "thread_key" => attrs["thread_key"] || attrs[:thread_key],
      "kind" => "assigned",
      "status" => "open",
      "summary" => attrs["summary"] || attrs[:summary],
      "quote" => attrs["quote"] || attrs[:quote] || "",
      "counterpart" => attrs["counterpart"] || attrs[:counterpart],
      "url" => attrs["url"] || attrs[:url],
      "due_on" => attrs["due_on"] || attrs[:due_on],
      "evidence_at" => attrs["evidence_at"] || attrs[:evidence_at] || now
    }

    if is_binary(source_id) and source_id != "" and valid?(entry) do
      Repo.transaction(fn ->
        case Repo.one(
               from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
             ) do
          %RecommendationProfile{} = profile ->
            if source_id in Comma.MemberSourceItems.enabled_source_ids(profile) do
              existing =
                Repo.get_by(OpenThread,
                  profile_id: profile_id,
                  source_id: source_id,
                  thread_key: entry["thread_key"],
                  kind: "assigned"
                )

              put(existing, profile, source_id, toolkit, entry, now)
              expire(profile_id, now)
              :ok
            else
              :skipped
            end

          nil ->
            :skipped
        end
      end)
    else
      {:error, :invalid_open_thread}
    end
  end

  @doc """
  Resolves any open threads for `profile_id` matching `url` when the underlying
  obligation is handled in Home or observed resolved externally.
  """
  def resolve_by_url(profile_id, url, opts \\ [])

  def resolve_by_url(profile_id, url, opts)
      when is_binary(profile_id) and is_binary(url) and url != "" do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    corrected? = Keyword.get(opts, :corrected?, false) == true
    source_id = Keyword.get(opts, :source_id)
    scoped? = is_binary(source_id) and source_id != ""

    Repo.transaction(fn ->
      from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
      |> Repo.one()

      case Comma.MemberSourceItems.url_alias_scope(profile_id, url, source_id) do
        :ambiguous ->
          0

        {:ok, urls, matched_source_id} ->
          query =
            from(t in OpenThread,
              where: t.profile_id == ^profile_id and t.url in ^urls and t.status == "open"
            )

          query =
            if scoped?,
              do: from(t in query, where: t.source_id == ^source_id),
              else: query

          threads = Repo.all(query)

          distinct_sources =
            [matched_source_id | Enum.map(threads, & &1.source_id)]
            |> Enum.filter(&(is_binary(&1) and &1 != ""))
            |> Enum.uniq()

          if not scoped? and length(distinct_sources) > 1 do
            0
          else
            Enum.each(threads, fn thread ->
              changes = %{status: "resolved", next_recheck_at: nil, changed_at: now}
              changes = if corrected?, do: Map.put(changes, :corrected_at, now), else: changes
              thread |> Ecto.Changeset.change(changes) |> Repo.update!()
            end)

            length(threads)
          end
      end
    end)
  end

  def resolve_by_url(_profile_id, _url, _opts), do: {:ok, 0}

  @doc """
  Resolves uncorrected open threads for `profile_id` identified by `closures`
  (maps carrying `:id`/`"id"` and a required `%DateTime{}` `:evidence_at`/`"evidence_at"`;
  entries without a valid `evidence_at` or bare UUID strings are skipped).
  Holds the profile `FOR UPDATE` lock and re-verifies enabled-source ownership,
  optional expected thread snapshot timestamps (`expected_thread_evidence_at`,
  `expected_thread_changed_at`), live pool evidence item eligibility, and
  monotonic `evidence_at` (`>= thread.evidence_at`). Advances `evidence_at` and
  never sets `corrected_at` so owner manual correction semantics stay intact.
  Returns `{:ok, resolved_ids}`.
  """
  def resolve_by_ids(profile_id, closures, opts \\ [])

  def resolve_by_ids(profile_id, closures, opts)
      when is_binary(profile_id) and is_list(closures) and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    normalized = normalize_closures(closures)

    valid_closures =
      Enum.reduce(normalized, %{}, fn {id, meta}, acc ->
        with {:ok, uuid} <- Ecto.UUID.cast(id),
             %DateTime{} <- meta.evidence_at do
          Map.put(acc, uuid, %{meta | id: uuid})
        else
          _ -> acc
        end
      end)

    if map_size(valid_closures) == 0 do
      {:ok, []}
    else
      Repo.transaction(fn ->
        case Repo.one(
               from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
             ) do
          %RecommendationProfile{} = profile ->
            enabled = Comma.MemberSourceItems.enabled_source_ids(profile)

            failed_ids =
              from(s in Comma.Data.MemberSourceState,
                where: s.profile_id == ^profile_id and s.source_id in ^enabled,
                select: {s.source_id, not is_nil(s.failure)},
                lock: "FOR SHARE"
              )
              |> Repo.all()
              |> Enum.flat_map(fn {id, failed?} -> if failed?, do: [id], else: [] end)

            enabled_ids = enabled -- failed_ids
            enabled_set = MapSet.new(enabled_ids)

            if enabled_ids == [] do
              []
            else
              valid_evidence_items =
                load_valid_evidence_items(profile_id, valid_closures, enabled_ids)

              from(t in OpenThread,
                where:
                  t.profile_id == ^profile_id and
                    t.id in ^Map.keys(valid_closures) and
                    t.source_id in ^enabled_ids and
                    t.status == "open" and
                    is_nil(t.corrected_at)
              )
              |> Repo.all()
              |> Enum.reduce([], fn thread, acc ->
                meta = Map.fetch!(valid_closures, thread.id)

                evidence_source_ok? =
                  is_nil(meta.evidence_source_id) or
                    MapSet.member?(enabled_set, meta.evidence_source_id)

                evidence_item_ok? =
                  case meta.evidence_item_id do
                    nil ->
                      true

                    item_id ->
                      case Map.get(valid_evidence_items, item_id) do
                        %{fingerprint: fp, source_id: sid, activity_at: %DateTime{} = live_at} ->
                          (is_nil(meta.evidence_fingerprint) or fp == meta.evidence_fingerprint) and
                            (is_nil(meta.evidence_source_id) or sid == meta.evidence_source_id) and
                            DateTime.compare(live_at, thread.evidence_at) != :lt and
                            DateTime.compare(live_at, now) != :gt

                        _ ->
                          false
                      end
                  end

                thread_snapshot_ok? =
                  (is_nil(meta.expected_thread_evidence_at) or
                     DateTime.compare(thread.evidence_at, meta.expected_thread_evidence_at) == :eq) and
                    (is_nil(meta.expected_thread_changed_at) or
                       (is_struct(thread.changed_at, DateTime) and
                          DateTime.compare(thread.changed_at, meta.expected_thread_changed_at) ==
                            :eq))

                evidence_time_ok? =
                  DateTime.compare(meta.evidence_at, thread.evidence_at) != :lt

                if evidence_source_ok? and evidence_item_ok? and thread_snapshot_ok? and
                     evidence_time_ok? do
                  next_evidence_at =
                    if(DateTime.compare(meta.evidence_at, thread.evidence_at) == :gt,
                      do: meta.evidence_at,
                      else: thread.evidence_at
                    )
                    |> ensure_usec_precision()

                  thread
                  |> Ecto.Changeset.change(%{
                    status: "resolved",
                    next_recheck_at: nil,
                    evidence_at: next_evidence_at,
                    changed_at: ensure_usec_precision(now)
                  })
                  |> Repo.update!()

                  [thread.id | acc]
                else
                  acc
                end
              end)
              |> Enum.reverse()
            end

          nil ->
            []
        end
      end)
    end
  end

  def resolve_by_ids(_profile_id, _closures, _opts), do: {:ok, []}

  defp load_valid_evidence_items(profile_id, valid_closures, enabled_ids) do
    item_ids =
      valid_closures
      |> Map.values()
      |> Enum.map(& &1.evidence_item_id)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    if item_ids == [] do
      %{}
    else
      from(i in Comma.Data.MemberSourceItem,
        join: s in Comma.Data.MemberSourceState,
        on: s.profile_id == i.profile_id and s.source_id == i.source_id,
        where:
          i.profile_id == ^profile_id and
            i.id in ^item_ids and
            i.source_id in ^enabled_ids and
            not i.baseline and
            i.toolkit not in ["googlecalendar", "outlookcalendar", "calendar"] and
            not is_nil(s.collected_at) and
            (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
            (is_nil(i.facts) or
               (fragment("coalesce(?->>'kind', '') != 'event'", i.facts) and
                  fragment("coalesce(?->>'draft', 'false') != 'true'", i.facts) and
                  fragment("coalesce(?->>'isDraft', 'false') != 'true'", i.facts) and
                  fragment("coalesce(?->>'state', '') != 'draft'", i.facts) and
                  fragment("coalesce(?->>'status', '') != 'draft'", i.facts))) and
            (is_nil(i.attention) or
               (fragment(
                  "coalesce(?->>'outcome', '') NOT IN ('deferred', 'retry', 'ignored', 'dismissed')",
                  i.attention
                ) and
                  fragment(
                    "coalesce(?->'assessment'->>'code', 'false') != 'true'",
                    i.attention
                  ) and
                  fragment(
                    "coalesce(?->'assessment'->>'junk', 'false') != 'true'",
                    i.attention
                  ) and
                  fragment(
                    "coalesce(?->'assessment'->>'role', '') != 'junk'",
                    i.attention
                  ))),
        lock: "FOR SHARE",
        select: {i.id, %{fingerprint: i.fingerprint, source_id: i.source_id, facts: i.facts}}
      )
      |> Repo.all()
      |> Enum.reduce(%{}, fn {id, info}, acc ->
        case evidence_activity_at(info.facts) do
          %DateTime{} = at_dt ->
            Map.put(acc, id, %{
              fingerprint: info.fingerprint,
              source_id: info.source_id,
              activity_at: at_dt
            })

          nil ->
            acc
        end
      end)
    end
  end

  defp evidence_activity_at(facts) when is_map(facts) do
    raw =
      facts["messageTimestamp"] || facts["occurredAt"] || facts["updated_at"] ||
        facts["updatedAt"]

    case raw do
      iso when is_binary(iso) and iso != "" ->
        case DateTime.from_iso8601(iso) do
          {:ok, dt, _offset} -> DateTime.shift_zone!(dt, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp evidence_activity_at(_facts), do: nil

  defp open_query(profile_id),
    do: from(t in OpenThread, where: t.profile_id == ^profile_id and t.status == "open")

  @doc """
  The owner's correction: `open`, `resolved` or `dismissed`. Only a thread of
  this profile changes. A resolved or dismissed thread stays so until the
  owner opens it again. It takes the profile lock that recording holds, so a
  correction and an extraction never overwrite each other.
  """
  def set_status(profile_id, id, status, now \\ SystemsClock.utc_now(), expected_version \\ nil)

  def set_status(profile_id, id, status, now, expected_version)
      when is_binary(profile_id) and is_binary(id) and status in @statuses do
    with {:ok, uuid} <- Ecto.UUID.cast(id) do
      # The extraction records under this lock, so a correction lands wholly
      # before or after it, never on the copy it read.
      Repo.transaction(fn ->
        profile =
          from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
          |> Repo.one()

        case Repo.get_by(OpenThread, id: uuid, profile_id: profile_id) do
          %OpenThread{} = thread ->
            if expected_version && review_version(thread) != expected_version,
              do: Repo.rollback(:proactive_target_required)

            corrected_at = if status == "open", do: nil, else: now

            thread
            |> Ecto.Changeset.change(
              status: status,
              corrected_at: corrected_at,
              changed_at: now,
              next_recheck_at: recheck_at(thread, status, thread.due_on, profile.timezone, now)
            )
            |> Repo.update!()

          nil ->
            Repo.rollback(:open_thread_not_found)
        end
      end)
    else
      _ -> {:error, :open_thread_not_found}
    end
  end

  def set_status(_profile_id, _id, _status, _now, _version), do: {:error, :invalid_open_thread}

  @doc "Deletes all of the profile's threads."
  def purge(profile_id) when is_binary(profile_id) do
    from(t in OpenThread, where: t.profile_id == ^profile_id) |> Repo.delete_all()
    :ok
  end

  defp ensure_usec_precision(%DateTime{microsecond: {us, _}} = dt),
    do: %{dt | microsecond: {us, 6}}
end
