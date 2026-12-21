defmodule CommaWeb.ProactiveDraftWorker do
  @moduledoc """
  Drafts the silent PRD of one desktop R proposal (`CommaWeb.ProactiveTr.draft/1`).

  Unique per `root_key` and `evidence_rev` among unfinished jobs only: a busy
  thread that triggers again while one is queued or running drafts once.
  "One judgment per evidence" is `Comma.ProactiveTrUsage.admit_evaluation/5`'s
  job, not this uniqueness; a job for evidence that already has a draft does
  nothing. A read that cannot see part of the discussion now has no evidence
  revision: the job retries after a token refills, at most 6 times. The
  job args hold ids only; the worker reads the discussion again with the
  owner's grant.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:root_key, :evidence_rev], states: :incomplete]

  @max_runs 6
  @max_local_lock_runs 32

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, attempt: attempt}) do
    lock_retry_s = CommaWeb.ProactiveTr.Drafts.lock_retry_s()
    local_expires = is_integer(args["local_writing_expires_at_ms"])

    case CommaWeb.ProactiveTr.draft(args) do
      {:snooze, seconds} when attempt < @max_runs ->
        {:snooze, seconds}

      {:snooze, ^lock_retry_s} when local_expires and attempt < @max_local_lock_runs ->
        {:snooze, lock_retry_s}

      {:snooze, _} ->
        if args["anchor_type"] == "desktop_note" or args["local_writing"] == true do
          CommaWeb.ProactiveLocalDocs.delete_staged(:writing, args)
        end

        :ok

      _ ->
        :ok
    end
  end
end
