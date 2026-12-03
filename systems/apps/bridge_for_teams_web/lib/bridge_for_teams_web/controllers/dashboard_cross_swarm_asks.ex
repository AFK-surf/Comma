defmodule BridgeForTeamsWeb.DashboardCrossSwarmAsks do
  @moduledoc """
  Cross-Swarm asks to one `"standard"` Agent Swarm, for
  `DashboardAPIController` (`BridgeForTeams.CrossSwarmAsks`): its settings
  (`enabled`, `reply_mode`), and the asks to it with their draft answers,
  which a lead approves or rejects. Only a lead of the Swarm (an explicit
  `admin` grant) or an Organization owner, read live on each call, gets an
  answer; everyone else, and every `"cxo"` or `"privacy"` Swarm, gets
  `project_not_found`.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.CrossSwarmAsks

  def settings(org, user, project_id),
    do: org |> CrossSwarmAsks.settings(user.id, project_id) |> answer(:settings)

  def update_settings(org, user, project_id, params, request_id) do
    org
    |> CrossSwarmAsks.update_settings(
      user.id,
      project_id,
      Map.take(params, ["enabled", "reply_mode"]),
      request_id: request_id
    )
    |> answer(:settings)
  end

  def list(org, user, project_id, params),
    do: org |> CrossSwarmAsks.list(user.id, project_id, params) |> answer(:page)

  def show(org, user, project_id, id),
    do: org |> CrossSwarmAsks.get(user.id, project_id, id) |> answer(:ask)

  def decide(org, user, project_id, id, decision, request_id) do
    fun = if decision == "approve", do: &CrossSwarmAsks.approve/5, else: &CrossSwarmAsks.reject/5
    org |> fun.(user.id, project_id, id, request_id: request_id) |> answer(:ask)
  end

  defp answer({:ok, settings}, :settings), do: {:ok, %{"settings" => settings}}
  defp answer({:ok, page}, :page), do: {:ok, page}
  defp answer({:ok, ask}, :ask), do: {:ok, %{"ask" => ask}}

  defp answer({:error, :not_found}, _kind),
    do: {:error, 404, "project_not_found", gettext("Agent Swarm not found."), %{}}

  defp answer({:error, :invalid_state}, _kind),
    do:
      {:error, 409, "invalid_state",
       gettext("This question cannot take this decision in its current state."), %{}}

  defp answer({:error, :invalid_settings}, _kind),
    do:
      {:error, 422, "invalid_settings",
       gettext("Send enabled (true or false) or reply_mode (lead_approval or auto_reply)."), %{}}

  defp answer({:error, _reason}, _kind),
    do:
      {:error, 503, "unavailable", gettext("The question could not be handled. Try again later."),
       %{}}
end
