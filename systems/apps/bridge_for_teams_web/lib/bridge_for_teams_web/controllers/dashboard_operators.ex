defmodule BridgeForTeamsWeb.DashboardOperators do
  @moduledoc """
  Existing AI colleagues (`BridgeForTeams.Operators`) for `DashboardAPIController`:
  pause/resume only.
  Org membership and Swarm visibility are checked by the controller; the
  Swarm `admin` check for changes is read here, live, by `Operators`.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.Operators

  def pause(org, user, project, %{"paused" => paused}) when is_boolean(paused) do
    case Operators.set_paused(org, project, user, paused) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> error(reason)
    end
  end

  def pause(_org, _user, _project, _params), do: error({:invalid, "paused"})

  defp error(:forbidden),
    do:
      {:error, 403, "forbidden",
       gettext("Only an admin of this Agent Swarm can change this AI colleague."), %{}}

  defp error({:invalid, field}), do: invalid(field)

  defp error(reason) when reason in [:not_found, :not_operator],
    do: {:error, 404, "operator_not_found", gettext("AI colleague not found."), %{}}

  defp error(reason) when reason in [:unavailable, :timeout],
    do:
      {:error, 503, "unavailable",
       gettext("The AI colleague could not be reached. Try again later."), %{}}

  defp error(_reason),
    do:
      {:error, 500, "write_failed", gettext("Could not save the AI colleague. Please try again."),
       %{}}

  defp invalid(field),
    do:
      {:error, 422, "invalid_operator", gettext("Check the highlighted field."),
       %{"fields" => %{field => [gettext("is invalid")]}}}
end
