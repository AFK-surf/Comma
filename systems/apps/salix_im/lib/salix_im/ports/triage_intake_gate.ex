defmodule SalixIM.Ports.TriageIntakeGate do
  @moduledoc """
  Lightweight single-call pre-gate for ambient Slack Triage intake.

  Runs before spawning a full investigation Task so obvious ambient chatter
  (casual banter, short acknowledgements, OOO notices, routine automated
  digests, bare link shares with no question, or already-answered peer threads)
  settles as silence in one toolless call. Any actionable question, alert,
  reaction-worthy milestone, durable team fact, or gate error fails open to
  `:investigate`, preserving the full Salix Worker Task path.
  """

  @type verdict ::
          {:silence, reason :: String.t(), explanation :: String.t(), meta :: map()}
          | :investigate

  @callback evaluate(snapshot :: map(), identity :: map(), opts :: keyword()) :: verdict()
end
