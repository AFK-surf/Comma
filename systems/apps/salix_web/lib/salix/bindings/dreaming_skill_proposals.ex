defmodule Salix.Bindings.DreamingSkillProposals do
  @moduledoc """
  Hands a press on a Dreaming Skill approval card to CFT, which owns the
  proposal and decides (`BridgeForTeams.DreamingSkillProposals`).
  """

  @behaviour SalixIM.Ports.DreamingSkillProposals

  # Named as a literal atom: Salix has no compile-time dependency on CFT.
  @proposals :"Elixir.BridgeForTeams.DreamingSkillProposals"

  @impl true
  def decide(request) do
    if SystemsRuntime.Proc.ensure_loaded?(@proposals),
      do: @proposals.decide_from_card(request),
      else: {:error, :bft_subsystem_unavailable}
  end
end
