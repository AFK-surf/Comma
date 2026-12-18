defmodule SalixIM.TestSupport.ChannelContextMarker do
  @moduledoc "Opens the channel context write gate for one test and puts back what was there."

  alias SalixStore.{CutoverMarkers, Repo}

  @name "channel_context_table_v1"

  def open! do
    previous =
      case Repo.query!(
             "SELECT completed_at, evidence FROM salix_cutover_markers WHERE name = $1",
             [@name]
           ) do
        %{rows: [[completed_at, evidence]]} -> {completed_at, evidence}
        %{rows: []} -> nil
      end

    :ok =
      CutoverMarkers.record(@name, %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    ExUnit.Callbacks.on_exit(fn -> restore(previous) end)
    :ok
  end

  defp restore(nil),
    do: Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@name])

  defp restore({completed_at, evidence}) do
    Repo.query!(
      """
      INSERT INTO salix_cutover_markers (name, completed_at, evidence)
      VALUES ($1, $2, $3)
      ON CONFLICT (name) DO UPDATE
      SET completed_at = EXCLUDED.completed_at, evidence = EXCLUDED.evidence
      """,
      [@name, completed_at, evidence]
    )
  end
end
