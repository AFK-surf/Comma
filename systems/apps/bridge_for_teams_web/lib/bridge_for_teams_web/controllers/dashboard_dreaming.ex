defmodule BridgeForTeamsWeb.DashboardDreaming do
  @moduledoc """
  The offline Dreaming schedule for `DashboardAPIController`
  (`BridgeForTeams.DreamingDistillation`): read it with its latest runs,
  turn it on or off or change its period, and start one window now. Only an
  Organization owner, read live on each call, gets an answer; everyone else
  gets the non-member 404 and a `denied` audit row.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.DreamingDistillation

  def show(org, user), do: org |> DreamingDistillation.get(user.id) |> answer()

  def update(org, user, params, request_id),
    do:
      org
      |> DreamingDistillation.update(user.id, Map.take(params, ~w(enabled period)),
        request_id: request_id
      )
      |> answer()

  def trigger(org, user, request_id),
    do: org |> DreamingDistillation.trigger(user.id, request_id: request_id) |> answer()

  defp answer({:ok, data}), do: {:ok, data}
  defp answer({:error, :org_owner_required}), do: :not_found

  defp answer({:error, reason}) when reason in [:invalid_enabled, :invalid_period],
    do:
      {:error, 422, Atom.to_string(reason), gettext("The Dreaming schedule is not valid."),
       %{"field" => reason |> Atom.to_string() |> String.replace_prefix("invalid_", "")}}

  defp answer({:error, reason})
       when reason in [
              :cxo_swarm_required,
              :cxo_swarm_missing,
              :cxo_global_read_required,
              :cxo_global_read_off,
              :org_inactive
            ],
       do:
         {:error, 409, Atom.to_string(reason),
          gettext("Dreaming needs an active CXO Agent Swarm with the CXO global read turned on."),
          %{}}

  defp answer({:error, :nothing_to_distill}),
    do:
      {:error, 409, "nothing_to_distill",
       gettext("There is no new time to distill since the last window."), %{}}

  defp answer({:error, _reason}),
    do:
      {:error, 503, "unavailable",
       gettext("The Dreaming schedule could not be handled. Try again later."), %{}}
end
