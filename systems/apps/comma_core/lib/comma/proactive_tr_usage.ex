defmodule Comma.ProactiveTrUsage do
  @moduledoc """
  The owner's bounded desktop T/R spend (`REQ-TR-02`, `REQ-TR-04`, `REQ-R-01`),
  admitted in one transaction under a per-owner advisory lock. The daily caps
  belong to the owner across all their Workspaces:

    * Targeted anchor reads: the same `(anchor_type, anchor_key)` desktop
      trigger at most once per 5 minutes, file ranking once per root per 10 seconds; per source a token bucket of 3
      that refills one token every 100 seconds (6 per 10 minutes); at most
      60 reads per owner in 24 hours. Regular reads (file ranking, desktop triggers and
      drafting) stop at 50; the other 10 stay for pre-delivery re-reads,
      Apply rechecks and preview permission probes, which are not held back
      by cooldown or bucket but count toward the 60.
    * Unified T/R evaluations: 30 per owner in 24 hours. A Jev `quiet`
      pre-gate spends none, and one `(root_key, evidence_rev)` is judged at
      most once a day (`seen?/4`).
    * Silent PRD generations: 5 per owner in 24 hours.

  The ledger holds at most about a hundred rows per owner a day; rows older
  than two days are swept hourly.
  """

  import Ecto.Query

  alias Comma.Data.ProactiveTrUsage, as: Usage
  alias Comma.Repo

  @day_ms 24 * 60 * 60 * 1000
  @cooldown_ms 5 * 60 * 1000
  @file_cooldown_ms 10_000
  @bucket_capacity 3
  @refill_ms 100_000
  @daily_reads 60
  @regular_reads 50
  @daily_evaluations 30
  @daily_drafts 5
  @daily_image_drafts 2
  @daily_demo_drafts 2
  @draft_kinds ~w(draft draft_image draft_demo)
  @retention_ms 2 * @day_ms

  def file_cooldown_ms, do: @file_cooldown_ms

  def limits do
    %{
      cooldown_ms: @cooldown_ms,
      bucket_capacity: @bucket_capacity,
      refill_ms: @refill_ms,
      daily_reads: @daily_reads,
      regular_reads: @regular_reads,
      daily_evaluations: @daily_evaluations,
      daily_drafts: @daily_drafts,
      daily_image_drafts: @daily_image_drafts,
      daily_demo_drafts: @daily_demo_drafts
    }
  end

  @doc """
  Admits one targeted read for `purpose` (`:file`, `:trigger`, `:draft` or
  `:reserved`) of `source_id` at `anchor_key`. Returns `:ok` (and records it)
  or `{:error, :cooldown | :rate_limited | :daily_budget_exhausted}`.
  """
  def admit_read(owner, workspace_id, purpose, source_id, anchor_key, root_key, %DateTime{} = now)
      when purpose in [:file, :trigger, :draft, :reserved] and is_binary(owner) and
             is_binary(workspace_id) do
    # File reads share the source and daily caps, with a separate cooldown per account and root.
    {anchor_key, cooldown} =
      case purpose do
        :file -> {"file:" <> root_key, @file_cooldown_ms}
        :trigger -> {anchor_key, @cooldown_ms}
        _ -> {anchor_key, 0}
      end

    admit(owner, now, fn rows ->
      reads = Enum.filter(rows, &(&1.kind in ["read", "read_reserved"]))
      regular = Enum.count(reads, &(&1.kind == "read"))
      now_ms = DateTime.to_unix(now, :millisecond)

      cond do
        cooldown > 0 and
            Enum.any?(
              reads,
              &(&1.anchor_key == anchor_key and now_ms - ms(&1.used_at) < cooldown)
            ) ->
          {:error, :cooldown}

        length(reads) >= @daily_reads ->
          {:error, :daily_budget_exhausted}

        purpose != :reserved and regular >= @regular_reads ->
          {:error, :daily_budget_exhausted}

        purpose != :reserved and
            bucket_tokens(
              Enum.filter(reads, &(&1.kind == "read" and &1.source_id == source_id)),
              now_ms
            ) <
              @refill_ms ->
          {:error, :rate_limited}

        true ->
          {:ok,
           %{
             workspace_id: workspace_id,
             kind: if(purpose == :reserved, do: "read_reserved", else: "read"),
             source_id: source_id,
             anchor_key: anchor_key,
             root_key: root_key
           }}
      end
    end)
  end

  @doc """
  Milliseconds until `source_id` has a token again for the owner (0 when it
  has one now): the wait a refused regular read reports. A spent daily cap
  waits for its oldest read to leave the 24-hour window.
  """
  def retry_after_ms(owner, source_id, %DateTime{} = now) do
    since = DateTime.add(now, -@day_ms, :millisecond)
    now_ms = DateTime.to_unix(now, :millisecond)

    reads =
      Repo.all(
        from(u in Usage,
          where:
            u.owner_user_id == ^owner and u.used_at > ^since and
              u.kind in ["read", "read_reserved"],
          order_by: [asc: u.used_at, asc: u.id]
        )
      )

    regular = Enum.filter(reads, &(&1.kind == "read"))

    daily_wait =
      cond do
        length(reads) >= @daily_reads -> ms(hd(reads).used_at) + @day_ms - now_ms
        length(regular) >= @regular_reads -> ms(hd(regular).used_at) + @day_ms - now_ms
        true -> 0
      end

    bucket_wait =
      max(
        0,
        @refill_ms - bucket_tokens(Enum.filter(regular, &(&1.source_id == source_id)), now_ms)
      )

    max(daily_wait, bucket_wait)
  end

  @doc """
  Milliseconds until the owner has a draft budget slot again for `kind`
  (`"prd"`, `"image"`, or `"demo"`): waits for the earliest blocking draft
  row to leave the 24-hour window (considering both the combined cap of 5
  and per-kind caps for `draft_image` / `draft_demo`).
  """
  def draft_retry_after_ms(owner, kind, %DateTime{} = now) when is_binary(owner) do
    since = DateTime.add(now, -@day_ms, :millisecond)
    now_ms = DateTime.to_unix(now, :millisecond)

    drafts =
      Repo.all(
        from(u in Usage,
          where: u.owner_user_id == ^owner and u.used_at > ^since and u.kind in @draft_kinds,
          order_by: [asc: u.used_at, asc: u.id]
        )
      )

    total_wait =
      if length(drafts) >= @daily_drafts,
        do: max(0, ms(hd(drafts).used_at) + @day_ms - now_ms),
        else: 0

    kind_wait =
      case kind do
        k when k in ["image", "draft_image"] ->
          images = Enum.filter(drafts, &(&1.kind == "draft_image"))

          if length(images) >= @daily_image_drafts,
            do: max(0, ms(hd(images).used_at) + @day_ms - now_ms),
            else: 0

        k when k in ["demo", "draft_demo"] ->
          demos = Enum.filter(drafts, &(&1.kind == "draft_demo"))

          if length(demos) >= @daily_demo_drafts,
            do: max(0, ms(hd(demos).used_at) + @day_ms - now_ms),
            else: 0

        _ ->
          0
      end

    max(total_wait, kind_wait)
  end

  @doc """
  Atomically reserves one draft budget slot (`"prd"`, `"image"`, or `"demo"`)
  under the owner's advisory lock and returns `{:ok, usage_id}` so callers can
  release the reservation if one-shot intent state expired before generation.
  """
  def reserve_draft(owner, workspace_id, "prd", root_key, _evidence_rev, %DateTime{} = now)
      when is_binary(owner) and is_binary(workspace_id) do
    admit_returning_id(owner, now, &decide_prd(&1, workspace_id, root_key))
  end

  def reserve_draft(owner, workspace_id, "image", root_key, evidence_rev, %DateTime{} = now)
      when is_binary(owner) and is_binary(workspace_id) and is_binary(root_key) and
             is_binary(evidence_rev) do
    admit_returning_id(
      owner,
      now,
      &decide_artifact(
        &1,
        workspace_id,
        "draft_image",
        @daily_image_drafts,
        root_key,
        evidence_rev
      )
    )
  end

  def reserve_draft(owner, workspace_id, "demo", root_key, evidence_rev, %DateTime{} = now)
      when is_binary(owner) and is_binary(workspace_id) and is_binary(root_key) and
             is_binary(evidence_rev) do
    admit_returning_id(
      owner,
      now,
      &decide_artifact(&1, workspace_id, "draft_demo", @daily_demo_drafts, root_key, evidence_rev)
    )
  end

  @doc "Deletes a previously reserved draft usage row for `owner`."
  def release_reservation(owner, usage_id) when is_binary(owner) and is_binary(usage_id) do
    {count, _} =
      from(u in Usage, where: u.id == ^usage_id and u.owner_user_id == ^owner)
      |> Repo.delete_all()

    count
  end

  def admit(owner, workspace_id, :draft, root_key, %DateTime{} = now) do
    admit(owner, now, &decide_prd(&1, workspace_id, root_key))
  end

  @doc "Atomically reserves one silent image draft (<=2/24h, combined <=5/24h, once per evidence)."
  def admit_image(owner, workspace_id, root_key, evidence_rev, %DateTime{} = now)
      when is_binary(root_key) and is_binary(evidence_rev),
      do:
        admit_artifact(
          owner,
          workspace_id,
          "draft_image",
          @daily_image_drafts,
          root_key,
          evidence_rev,
          now
        )

  @doc "Atomically reserves one silent demo draft (<=2/24h, combined <=5/24h, once per evidence)."
  def admit_demo(owner, workspace_id, root_key, evidence_rev, %DateTime{} = now)
      when is_binary(root_key) and is_binary(evidence_rev),
      do:
        admit_artifact(
          owner,
          workspace_id,
          "draft_demo",
          @daily_demo_drafts,
          root_key,
          evidence_rev,
          now
        )

  defp admit_artifact(owner, workspace_id, kind, cap, root_key, evidence_rev, now) do
    admit(owner, now, &decide_artifact(&1, workspace_id, kind, cap, root_key, evidence_rev))
  end

  defp decide_prd(rows, workspace_id, root_key) do
    if Enum.count(rows, &(&1.kind in @draft_kinds)) >= @daily_drafts,
      do: {:error, :daily_budget_exhausted},
      else: {:ok, %{workspace_id: workspace_id, kind: "draft", root_key: root_key}}
  end

  defp decide_artifact(rows, workspace_id, kind, cap, root_key, evidence_rev) do
    cond do
      Enum.any?(
        rows,
        &(&1.kind == kind and &1.root_key == root_key and &1.evidence_rev == evidence_rev)
      ) ->
        {:error, :already_dispatched}

      Enum.count(rows, &(&1.kind in @draft_kinds)) >= @daily_drafts or
          Enum.count(rows, &(&1.kind == kind)) >= cap ->
        {:error, :daily_budget_exhausted}

      true ->
        {:ok,
         %{
           workspace_id: workspace_id,
           kind: kind,
           root_key: root_key,
           evidence_rev: evidence_rev
         }}
    end
  end

  @doc """
  Admits the one unified evaluation of `root_key` at `evidence_rev`, under
  the owner's lock: `{:error, :seen}` when that evidence was already judged
  (by a desktop trigger or a draft job), `{:error, :daily_budget_exhausted}`
  past 30 a day, else `:ok` and it is recorded. Desktop triggers and draft
  jobs share this one decision.
  """
  def admit_evaluation(owner, workspace_id, root_key, evidence_rev, %DateTime{} = now)
      when is_binary(root_key) and is_binary(evidence_rev) do
    admit(owner, now, fn rows ->
      cond do
        Enum.any?(
          rows,
          &(&1.kind in ["evaluate", "quiet"] and &1.root_key == root_key and
                &1.evidence_rev == evidence_rev)
        ) ->
          {:error, :seen}

        Enum.count(rows, &(&1.kind == "evaluate")) >= @daily_evaluations ->
          {:error, :daily_budget_exhausted}

        true ->
          {:ok,
           %{
             workspace_id: workspace_id,
             kind: "evaluate",
             root_key: root_key,
             evidence_rev: evidence_rev
           }}
      end
    end)
  end

  @doc "Notes a `quiet` pre-gate of `root_key` at `evidence_rev`; it spends no evaluation."
  def note_quiet(owner, workspace_id, root_key, evidence_rev, %DateTime{} = now) do
    admit(owner, now, fn _rows ->
      {:ok,
       %{
         workspace_id: workspace_id,
         kind: "quiet",
         root_key: root_key,
         evidence_rev: evidence_rev
       }}
    end)
  end

  @doc """
  Whether the owner's `root_key` at `evidence_rev` was already judged (a
  quiet pre-gate or an evaluation) in the last 24 hours.
  """
  def seen?(owner, root_key, evidence_rev, %DateTime{} = now)
      when is_binary(root_key) and is_binary(evidence_rev) do
    since = DateTime.add(now, -@day_ms, :millisecond)

    Repo.exists?(
      from(u in Usage,
        where:
          u.owner_user_id == ^owner and u.used_at > ^since and u.root_key == ^root_key and
            u.evidence_rev == ^evidence_rev and u.kind in ["evaluate", "quiet"]
      )
    )
  end

  def seen?(_owner, _root_key, _evidence_rev, _now), do: false

  @doc """
  Whether an artifact draft (`"image"` / `"demo"`) for `(root_key, evidence_rev)`
  was already reserved/dispatched in the last 24 hours.
  """
  def artifact_dispatched?(owner, kind, root_key, evidence_rev, %DateTime{} = now)
      when is_binary(owner) and is_binary(root_key) and is_binary(evidence_rev) do
    usage_kind =
      case kind do
        k when k in ["image", "draft_image"] -> "draft_image"
        k when k in ["demo", "draft_demo"] -> "draft_demo"
        _ -> nil
      end

    if is_binary(usage_kind) do
      since = DateTime.add(now, -@day_ms, :millisecond)

      Repo.exists?(
        from(u in Usage,
          where:
            u.owner_user_id == ^owner and u.used_at > ^since and u.kind == ^usage_kind and
              u.root_key == ^root_key and u.evidence_rev == ^evidence_rev
        )
      )
    else
      false
    end
  end

  def artifact_dispatched?(_owner, _kind, _root_key, _evidence_rev, _now), do: false

  defp admit(owner, now, decide) do
    case admit_returning_id(owner, now, decide) do
      {:ok, _id} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp admit_returning_id(owner, now, decide) do
    result =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
          "proactive_tr_usage:" <> owner
        ])

        since = DateTime.add(now, -@day_ms, :millisecond)

        rows =
          Repo.all(
            from(u in Usage,
              where: u.owner_user_id == ^owner and u.used_at > ^since,
              order_by: [asc: u.used_at, asc: u.id]
            )
          )

        case decide.(rows) do
          {:ok, attrs} ->
            row =
              Repo.insert!(struct(Usage, Map.merge(attrs, %{owner_user_id: owner, used_at: now})))

            row.id

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, id} -> {:ok, id}
      {:error, reason} -> {:error, reason}
    end
  end

  # The bucket in token-milliseconds: full is `capacity * refill_ms`, a read
  # costs `refill_ms`, and it refills one millisecond per millisecond.
  defp bucket_tokens(reads, now_ms) do
    full = @bucket_capacity * @refill_ms

    {tokens, last} =
      Enum.reduce(reads, {full, nil}, fn read, {tokens, last} ->
        at = ms(read.used_at)
        tokens = if last, do: min(full, tokens + (at - last)), else: tokens
        {tokens - @refill_ms, at}
      end)

    if last, do: min(full, tokens + (now_ms - last)), else: tokens
  end

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  @doc "Deletes up to `batch` ledger rows older than two days."
  def sweep(%DateTime{} = now, batch \\ 1_000) do
    cutoff = DateTime.add(now, -@retention_ms, :millisecond)

    ids = from(u in Usage, where: u.used_at < ^cutoff, limit: ^batch, select: u.id)

    {count, _} = from(u in Usage, where: u.id in subquery(ids)) |> Repo.delete_all()
    count
  end
end
