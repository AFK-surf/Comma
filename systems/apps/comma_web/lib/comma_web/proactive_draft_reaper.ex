defmodule CommaWeb.ProactiveDraftReaper do
  @moduledoc """
  Hard-deletes disposable silent PRD drafts (`Comma.ProactiveDrafts`).

  One unique job per draft and `row_generation` runs at its `expires_at`
  (scheduled on create) or its `burn_at` (scheduled on discard). It deletes
  the row only when it has expired, or when the burn of that same generation
  is due: an undone discard or a rewrite leaves it. The hourly sweep
  (`%{"sweep" => true}`) deletes any expired or burned row a lost job left,
  and the T/R usage ledger older than two days.

  A client that closes its preview offline cannot send the discard; until it
  reconnects, the server relies on `expires_at` and the 60-second preview
  lease, not on a 10-second burn.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:draft_id, :row_generation, :at_ms],
      states: :incomplete
    ]

  alias Comma.{ProactiveDrafts, ProactiveTrUsage}

  @batch 1_000
  @max_batches 20

  @doc "Schedules the delete of `row` at `at`."
  def schedule(row, %DateTime{} = at, ports \\ %{}) do
    job =
      new(
        %{
          "draft_id" => row.id,
          "row_generation" => row.row_generation,
          "at_ms" => DateTime.to_unix(at, :millisecond)
        },
        scheduled_at: at
      )

    enqueue = Map.get(ports, :enqueue) || fn job -> Oban.insert(Comma.Oban, job) end
    enqueue.(job)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"sweep" => true}}) do
    now = SystemsClock.utc_now()

    for sweep <- [&ProactiveDrafts.sweep/2, &ProactiveTrUsage.sweep/2] do
      Enum.reduce_while(1..@max_batches, :ok, fn _batch, :ok ->
        if sweep.(now, @batch) < @batch, do: {:halt, :ok}, else: {:cont, :ok}
      end)
    end

    :ok
  end

  def perform(%Oban.Job{args: %{"draft_id" => id, "row_generation" => generation}}) do
    ProactiveDrafts.reap(id, generation, SystemsClock.utc_now())
    :ok
  end
end
