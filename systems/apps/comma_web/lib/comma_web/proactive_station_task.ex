defmodule CommaWeb.ProactiveStationTask do
  @moduledoc """
  Retired station-task Home projection worker.

  Station-hosted tasks are surfaced in the Monoid Tasks rail without pushing
  automatic proactive Home messages. This Oban drain stub completes any legacy
  queued jobs cleanly during rolling deploys.
  """
  use Oban.Worker, queue: :comma_external, max_attempts: 1

  @impl Oban.Worker
  def perform(_job), do: :ok
end
