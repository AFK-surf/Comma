defmodule SalixIM.Ports.DreamingSkillProposals do
  @moduledoc """
  Outbound port for a press on a Dreaming Skill approval card
  (`SalixIM.DreamingSkillCards`). CFT owns the proposal and decides
  (`BridgeForTeams.DreamingSkillProposals.decide_from_card/1`): it checks
  that the presser is the owner the card was sent to and is an Organization
  owner now, then moves the proposal.

  `request` carries `"tenant_id"`, `"group_id"` and `"connect_id"` of the
  connect that received the press, `"operator_open_id"`, `"message_id"` (the
  pressed card), `"proposal_id"` and `"decision"` (`"approve"` or
  `"reject"`).

  Answers `{:ok, %{"view" => view, "cards" => cards}}` with the proposal as
  the card shows it now and the other cards to change
  (`[%{"connect_id", "message_id"}]`), `{:refused, reason}` (`:not_yours`,
  `:not_owner`, `:expired`) when the press decides nothing, or
  `{:error, reason}` when CFT could not answer, so the press can come again.
  """

  @callback decide(request :: map()) :: {:ok, map()} | {:refused, atom()} | {:error, term()}

  def decide(request), do: impl().decide(request)

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :dreaming_skill_proposals_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.DreamingSkillProposals

    @impl true
    def decide(_request), do: {:error, :dreaming_skill_proposals_not_configured}
  end
end
