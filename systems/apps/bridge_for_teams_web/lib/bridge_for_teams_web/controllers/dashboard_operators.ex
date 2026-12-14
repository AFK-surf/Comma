defmodule BridgeForTeamsWeb.DashboardOperators do
  @moduledoc """
  AI colleagues (`BridgeForTeams.Operators`) for `DashboardAPIController`:
  the hire form's options, the one-step hire, an Operator's badge, its
  changes (charter, lead, mentor, upgrade of an existing Swarm), pause,
  and corrections of its plan and memory documents.
  Org membership and Swarm visibility are checked by the controller; the
  hire's create permission and the Swarm `admin` check for changes are read
  here, live, by `Operators`.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.Operators
  alias BridgeForTeamsWeb.Dashboard.CoreComponents

  def hire_options(org, user), do: {:ok, Operators.hire_options(org, user)}

  def hire(org, user, params) do
    case Operators.hire(org, user, params) do
      {:ok, project} ->
        {:ok,
         %{
           "project" => %{"id" => project.id, "name" => project.name, "slug" => project.slug},
           "href" => "/orgs/#{org.slug}/projects/#{project.id}"
         }}

      {:error, reason} ->
        error(reason)
    end
  end

  def show(org, user, project) do
    case Operators.overview(org, project, user) do
      {:ok, overview} -> {:ok, %{"operator" => overview}}
      {:error, reason} -> error(reason)
    end
  end

  def update(org, user, project, params) do
    with {:ok, updated} <- Operators.update_operator(org, project, user, params),
         {:ok, overview} <- Operators.overview(org, updated, user) do
      {:ok, %{"operator" => overview}}
    else
      {:error, reason} -> error(reason)
    end
  end

  def pause(org, user, project, %{"paused" => paused}) when is_boolean(paused) do
    case Operators.set_paused(org, project, user, paused) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> error(reason)
    end
  end

  def pause(_org, _user, _project, _params), do: error({:invalid, "paused"})

  def update_doc(org, user, project, doc, params) do
    if Map.has_key?(params, "base_revision") do
      case Operators.update_doc(
             org,
             project,
             user,
             doc,
             params["content"],
             params["base_revision"]
           ) do
        {:ok, block} -> {:ok, %{"doc" => block}}
        {:error, reason} -> error(reason)
      end
    else
      error({:invalid, "base_revision"})
    end
  end

  defp error(:forbidden),
    do:
      {:error, 403, "forbidden",
       gettext("Only an admin of this Agent Swarm can change this AI colleague."), %{}}

  defp error(:swarm_creation_approval_required),
    do:
      {:error, 403, "swarm_creation_approval_required",
       gettext("Ask an organization owner to create an Agent Swarm."), %{}}

  defp error(:project_quota_reached),
    do:
      {:error, 403, "project_quota_reached",
       gettext("You have reached the number of Agent Swarms you can create."), %{}}

  defp error(:department_forbidden),
    do:
      {:error, 403, "forbidden",
       gettext("Only organization owners and admins can assign a department."), %{}}

  defp error(:invalid_department),
    do: invalid("department_id")

  defp error(:unknown_doc),
    do: {:error, 404, "operator_doc_not_found", gettext("That document cannot be edited."), %{}}

  defp error(:doc_too_large),
    do:
      {:error, 422, "operator_doc_too_large",
       gettext("The text is too long. Keep it under 64 KB."),
       %{"fields" => %{"content" => [gettext("is too long")]}}}

  defp error(:doc_changed),
    do:
      {:error, 409, "operator_doc_changed",
       gettext("It changed since you opened it. Close, reopen and make your change again."), %{}}

  defp error({:invalid, field}), do: invalid(field)

  defp error(:no_changes),
    do: {:error, 422, "no_changes", gettext("Nothing to change."), %{}}

  defp error(:swarm_lead_exists),
    do:
      {:error, 409, "swarm_lead_exists",
       gettext("This Agent Swarm already has a lead. Remove that lead first."), %{}}

  defp error(:conflict),
    do:
      {:error, 409, "operator_changed",
       gettext("Someone else changed this AI colleague. Reload and try again."), %{}}

  defp error(:effective_target_limit_exceeded),
    do: BridgeForTeamsWeb.DashboardProjects.effective_target_limit_error()

  defp error(%Ecto.Changeset{} = changeset),
    do:
      {:error, 422, "invalid_project", gettext("Couldn't create the AI colleague."),
       %{"fields" => Ecto.Changeset.traverse_errors(changeset, &CoreComponents.translate_error/1)}}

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
