defmodule SalixStore.CutoverMarkers do
  @moduledoc """
  Pages of a pass that runs once after a rollout, recorded by a marker in
  `salix_cutover_markers`: a run cut off resumes after its last finished
  page, and once the pass is done, running it again does nothing.
  """

  alias SalixStore.Repo

  @doc """
  One page of the pass under marker `name`. `step` takes the position the
  marker recorded (nil: the start) and answers `{:ok, %{processed: n, next:
  position}}`, where position is any JSON value and nil means the pass is
  done, with `failed: n` for records it left as they were (the marker adds
  them up), or `{:error, reason}`, which leaves the marker as it was so the
  same page runs again. The marker then takes the next position unless another run
  moved it meanwhile (the pages give the same result when they run again);
  then the answer is not done, and the next call reads the marker again. Once
  the marker is `complete`, `step` is not called. Answers
  `{:ok, %{processed: n, done: boolean}}`.

  No transaction is held while `step` runs: its pages write through their own.
  """
  def page(name, step) when is_binary(name) and is_function(step, 1) do
    Repo.query!(
      "INSERT INTO salix_cutover_markers (name, completed_at, evidence) VALUES ($1, now(), $2) ON CONFLICT (name) DO NOTHING",
      [name, %{"phase" => "running", "position" => nil, "processed" => 0}]
    )

    %{rows: [[evidence]]} =
      Repo.query!("SELECT evidence FROM salix_cutover_markers WHERE name = $1", [name])

    if evidence["phase"] == "complete" do
      {:ok,
       %{
         processed: 0,
         pending_claim: evidence["pending_claim"] || 0,
         done: true
       }}
    else
      start_pos =
        if evidence["phase"] == "skipped_not_deployed", do: nil, else: evidence["position"]

      with {:ok, %{processed: processed, next: next} = result} <- step.(start_pos) do
        page_pending = Map.get(result, :pending_claim, 0)
        total_pending = (evidence["pending_claim"] || 0) + page_pending

        prev_pending_ids =
          case evidence["pending_claim_ids"] do
            ids when is_list(ids) -> ids
            _ -> []
          end

        page_pending_ids =
          case Map.get(result, :pending_claim_ids) do
            ids when is_list(ids) -> ids
            _ -> []
          end

        merged_pending_ids =
          (prev_pending_ids ++ page_pending_ids)
          |> Enum.uniq()
          |> Enum.take(100)

        prev_durable = evidence["durable_cleared_total"] || 0

        {effective_processed, next_durable} =
          case Map.get(result, :durable_cleared_total) do
            total when is_integer(total) and total >= 0 ->
              new_durable = max(prev_durable, total)
              {max(processed, new_durable - prev_durable), new_durable}

            _ ->
              {processed, prev_durable}
          end

        next_phase =
          cond do
            Map.get(result, :skipped_not_deployed) == true -> "skipped_not_deployed"
            is_nil(next) -> "complete"
            true -> "running"
          end

        next_evidence =
          %{
            "phase" => next_phase,
            "position" => next,
            "processed" => (evidence["processed"] || 0) + effective_processed,
            "failed" => (evidence["failed"] || 0) + Map.get(result, :failed, 0)
          }
          |> then(fn map ->
            if next_durable > 0 do
              Map.put(map, "durable_cleared_total", next_durable)
            else
              map
            end
          end)
          |> then(fn map ->
            if total_pending > 0 do
              map
              |> Map.put("pending_claim", total_pending)
              |> Map.put("pending_claim_ids", merged_pending_ids)
            else
              map
            end
          end)

        %{num_rows: recorded} =
          Repo.query!(
            "UPDATE salix_cutover_markers SET evidence = $2, completed_at = now() WHERE name = $1 AND evidence = $3",
            [name, next_evidence, evidence]
          )

        {:ok,
         %{
           processed: processed,
           pending_claim: page_pending,
           done: recorded == 1 and is_nil(next)
         }}
      end
    end
  end

  @forwarded_blob_isolation_marker "forwarded_blob_isolation_v1"

  @doc "Marker name gating personal tenant erasure until cross-tenant blobs are isolated."
  @spec forwarded_blob_isolation_marker() :: String.t()
  def forwarded_blob_isolation_marker, do: @forwarded_blob_isolation_marker

  @doc """
  True only when `forwarded_blob_isolation_v1` reached `phase == "complete"`,
  `failed == 0`, `post_apply_verified == true`, and
  `post_apply_live_shared_blob_uuids == 0`.
  """
  @spec forwarded_blob_isolation_complete?() :: boolean()
  def forwarded_blob_isolation_complete? do
    case get(@forwarded_blob_isolation_marker) do
      %{
        "phase" => "complete",
        "failed" => 0,
        "post_apply_verified" => true,
        "post_apply_live_shared_blob_uuids" => 0
      } ->
        true

      _ ->
        false
    end
  end

  @doc """
  Atomically claims exclusive ownership of a `forwarded_blob_isolation_v1` apply
  run, revoking any prior `"complete"` marker to `"running"` before scanning.
  """
  @spec claim_forwarded_blob_isolation_run(String.t()) :: :ok | {:error, :already_running}
  def claim_forwarded_blob_isolation_run(run_id) when is_binary(run_id) and run_id != "" do
    evidence = %{"phase" => "running", "run_id" => run_id}

    %{num_rows: count} =
      Repo.query!(
        """
        INSERT INTO salix_cutover_markers (name, completed_at, evidence)
        VALUES ($1, now(), $2)
        ON CONFLICT (name) DO UPDATE
        SET completed_at = now(),
            evidence = EXCLUDED.evidence
        WHERE salix_cutover_markers.evidence->>'phase' IS DISTINCT FROM 'running'
           OR salix_cutover_markers.completed_at < now() - interval '35 minutes'
        RETURNING name
        """,
        [@forwarded_blob_isolation_marker, evidence]
      )

    if count == 1, do: :ok, else: {:error, :already_running}
  end

  @doc """
  Atomically finalizes a claimed `forwarded_blob_isolation_v1` run only if
  `run_id` still owns the marker row. Writing `phase == "complete"` also
  requires the 35-minute running lease to still be active.
  """
  @spec finish_forwarded_blob_isolation_run(String.t(), map()) ::
          :ok | {:error, :run_lost_ownership}
  def finish_forwarded_blob_isolation_run(run_id, evidence)
      when is_binary(run_id) and run_id != "" and is_map(evidence) do
    evidence = Map.put(evidence, "run_id", run_id)

    sql =
      if Map.get(evidence, "phase") == "complete" do
        """
        UPDATE salix_cutover_markers
        SET completed_at = now(),
            evidence = $3
        WHERE name = $1
          AND evidence->>'run_id' = $2
          AND evidence->>'phase' = 'running'
          AND completed_at >= now() - interval '35 minutes'
        RETURNING name
        """
      else
        """
        UPDATE salix_cutover_markers
        SET completed_at = now(),
            evidence = $3
        WHERE name = $1
          AND evidence->>'run_id' = $2
        RETURNING name
        """
      end

    %{num_rows: count} =
      Repo.query!(sql, [@forwarded_blob_isolation_marker, run_id, evidence])

    if count == 1, do: :ok, else: {:error, :run_lost_ownership}
  end

  @doc "Returns the stored evidence map for marker `name`, or `nil` when absent."
  @spec get(String.t()) :: map() | nil
  def get(name) when is_binary(name) and name != "" do
    case Repo.query!("SELECT evidence FROM salix_cutover_markers WHERE name = $1", [name]) do
      %{rows: [[evidence]]} when is_map(evidence) -> evidence
      _ -> nil
    end
  end

  @doc """
  True only when marker `name` reached `phase == "complete"` with zero failures
  (`(evidence["failed"] || 0) == 0`).
  """
  @spec completed_cleanly?(String.t()) :: boolean()
  def completed_cleanly?(name) when is_binary(name) and name != "" do
    case get(name) do
      %{"phase" => "complete"} = evidence -> (evidence["failed"] || 0) == 0
      _ -> false
    end
  end

  @doc """
  Upserts a marker's evidence map (for explicit single-shot or re-runnable
  ops backfills such as `ForwardedBlobBackfill`).
  """
  @spec record(String.t(), map()) :: :ok
  def record(name, evidence) when is_binary(name) and name != "" and is_map(evidence) do
    Repo.query!(
      """
      INSERT INTO salix_cutover_markers (name, completed_at, evidence)
      VALUES ($1, now(), $2)
      ON CONFLICT (name) DO UPDATE
      SET completed_at = now(),
          evidence = EXCLUDED.evidence
      """,
      [name, evidence]
    )

    :ok
  end

  @doc """
  Atomically locks a strictly monotonic protocol floor in `salix_cutover_markers`
  via a single SQL `INSERT ... ON CONFLICT DO UPDATE` using `GREATEST(...)`,
  never reading-then-overwriting. Returns `{:ok, locked_version}` or
  `{:error, :unavailable}`.
  """
  @spec lock_monotonic_floor(String.t(), pos_integer(), map()) ::
          {:ok, pos_integer()} | {:error, :unavailable}
  def lock_monotonic_floor(name, min_protocol_version, extra_evidence \\ %{})
      when is_binary(name) and name != "" and is_integer(min_protocol_version) and
             min_protocol_version > 0 and is_map(extra_evidence) do
    initial_evidence =
      extra_evidence
      |> Map.put("phase", "locked")
      |> Map.put("min_protocol_version", min_protocol_version)
      |> Map.put("failed", 0)

    case Repo.query(
           """
           INSERT INTO salix_cutover_markers (name, completed_at, evidence)
           VALUES ($1, now(), $2::jsonb)
           ON CONFLICT (name) DO UPDATE
           SET completed_at = now(),
               evidence = (salix_cutover_markers.evidence || EXCLUDED.evidence)
                 || jsonb_build_object(
                   'phase', 'locked',
                   'min_protocol_version',
                   GREATEST(
                     COALESCE((salix_cutover_markers.evidence->>'min_protocol_version')::bigint, 0),
                     $3::bigint
                   )
                 )
           RETURNING (evidence->>'min_protocol_version')::bigint
           """,
           [name, initial_evidence, min_protocol_version]
         ) do
      {:ok, %{rows: [[locked]]}} when is_integer(locked) and locked >= min_protocol_version ->
        {:ok, locked}

      _error ->
        {:error, :unavailable}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end
end
