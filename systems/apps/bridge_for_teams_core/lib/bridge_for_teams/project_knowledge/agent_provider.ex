defmodule BridgeForTeams.ProjectKnowledge.AgentProvider do
  @moduledoc """
  Runtime adapter from a Salix Agent identity to BFT project knowledge: its
  project assertions and the sourced-context overlay. Triage context is never
  added here.
  """

  alias BridgeForTeams.{ProjectKnowledge, Repo}
  alias BridgeForTeams.Schema.Agent
  alias BridgeForTeams.SourcedContext.Grounding

  def retrieve(salix_agent_id, question, _context) do
    if SystemsRuntime.Proc.whereis(Repo) do
      case BridgeForTeams.Agents.get_agent(salix_agent_id) do
        {:ok, %Agent{} = agent} ->
          if Agent.active?(agent) do
            base = ProjectKnowledge.ground_for_agent(agent.id, question)

            overlay =
              Grounding.ground_for_project_agent(
                agent.id,
                question,
                Grounding.project_agent_capability(agent)
              )

            Grounding.merge_results(base, overlay)
          else
            :none
          end

        _ ->
          :none
      end
    else
      :none
    end
  end
end
