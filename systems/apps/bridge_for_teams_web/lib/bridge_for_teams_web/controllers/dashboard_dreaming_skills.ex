defmodule BridgeForTeamsWeb.DashboardDreamingSkills do
  @moduledoc """
  Dreaming Skill proposals for `DashboardAPIController`
  (`BridgeForTeams.DreamingSkillProposals`): list, read, create, approve,
  reject and revoke. Only an Organization owner, read live on each call, gets
  an answer; the controller gives everyone else the non-member 404.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.DreamingSkillProposals

  @create_fields ~w(skill_name skill_description skill_body target_project_ids evidence_refs
                    source_window_key)

  def list(org, user, params),
    do: org |> DreamingSkillProposals.list(user.id, params) |> answer()

  def show(org, user, id),
    do: org |> DreamingSkillProposals.get(user.id, id) |> answer()

  def create(org, user, params, request_id) do
    case DreamingSkillProposals.create(
           org,
           user.id,
           Map.take(params, @create_fields),
           request_id: request_id
         ) do
      {:ok, proposal, created} ->
        {:ok, %{"proposal" => proposal, "created" => created == :created}}

      other ->
        answer(other)
    end
  end

  def decide(org, user, id, decision, request_id) do
    fun =
      case decision do
        "approve" -> &DreamingSkillProposals.approve/4
        "reject" -> &DreamingSkillProposals.reject/4
        "revoke" -> &DreamingSkillProposals.revoke/4
      end

    org |> fun.(user.id, id, request_id: request_id) |> answer()
  end

  defp answer({:ok, %{"proposals" => _} = page}), do: {:ok, page}
  defp answer({:ok, proposal}), do: {:ok, %{"proposal" => proposal}}

  defp answer({:error, :org_owner_required}), do: :not_found

  defp answer({:error, :not_found}),
    do: {:error, 404, "proposal_not_found", gettext("Skill proposal not found."), %{}}

  defp answer({:error, :invalid_state}),
    do:
      {:error, 409, "invalid_state",
       gettext("This Skill proposal cannot take this decision in its current state."), %{}}

  defp answer({:error, reason})
       when reason in [
              :invalid_skill_name,
              :invalid_skill_description,
              :invalid_skill_body,
              :invalid_targets,
              :invalid_evidence_refs,
              :invalid_source_window_key
            ],
       do:
         {:error, 422, Atom.to_string(reason), gettext("The Skill proposal is not valid."),
          %{"field" => reason |> Atom.to_string() |> String.replace_prefix("invalid_", "")}}

  defp answer({:error, _reason}),
    do:
      {:error, 503, "unavailable",
       gettext("The Skill proposal could not be handled. Try again later."), %{}}
end
