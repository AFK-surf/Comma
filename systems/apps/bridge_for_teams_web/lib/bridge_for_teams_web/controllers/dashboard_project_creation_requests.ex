defmodule BridgeForTeamsWeb.DashboardProjectCreationRequests do
  @moduledoc """
  The dashboard API of Agent Swarm creation requests under strict Swarm
  governance (`BridgeForTeams.ProjectCreationRequests`), for
  `DashboardAPIController`. Every org member submits, lists their own, reads
  and cancels their own; only an org owner lists every request, approves and
  rejects.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.ProjectCreationRequests
  alias BridgeForTeams.Schema.{ProjectCreationRequest, User}

  @doc "Submit a request (`name`, optional `reason` and `lead_user_id`)."
  def create(org, user, params) do
    params = Map.take(params, ~w(name reason lead_user_id))

    case ProjectCreationRequests.submit(org, user.id, params, opts(user)) do
      {:ok, request} ->
        {:ok, %{"request" => public(preload(request))}}

      {:error, reason} ->
        error(reason)
    end
  end

  @doc "One page of requests: all for an owner, the caller's own for anyone else."
  def index(org, user, params) do
    opts =
      [status: params["status"], after: params["cursor"]]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    case ProjectCreationRequests.list(org, user.id, opts) do
      {:ok, page} ->
        {:ok,
         %{
           "requests" => Enum.map(page.entries, &public/1),
           "next_cursor" => page.next_cursor
         }}

      {:error, reason} ->
        error(reason)
    end
  end

  @doc "One request, for an owner or its requester."
  def show(org, user, id) do
    case ProjectCreationRequests.fetch(org, user.id, id, opts(user)) do
      {:ok, request} -> {:ok, %{"request" => public(request)}}
      {:error, reason} -> error(reason)
    end
  end

  @doc "The requester cancels a pending request."
  def cancel(org, user, id) do
    case ProjectCreationRequests.cancel(org, user.id, id, opts(user)) do
      {:ok, request} -> {:ok, %{"request" => public(preload(request))}}
      {:error, reason} -> error(reason)
    end
  end

  @doc "An owner approves a pending request; the Agent Swarm is created."
  def approve(org, user, id, params) do
    case ProjectCreationRequests.approve(org, user.id, id, opts(user, params)) do
      {:ok, %{request: request, project: project}} ->
        {:ok,
         %{
           "request" => public(preload(request)),
           "project" => %{"id" => project.id, "name" => project.name, "slug" => project.slug}
         }}

      {:error, reason} ->
        error(reason)
    end
  end

  @doc "An owner rejects a pending request, with an optional `note`."
  def reject(org, user, id, params) do
    case ProjectCreationRequests.reject(org, user.id, id, opts(user, params)) do
      {:ok, request} -> {:ok, %{"request" => public(preload(request))}}
      {:error, reason} -> error(reason)
    end
  end

  defp opts(user, params \\ %{}) do
    [
      actor_label: user.email,
      request_id: SystemsRuntime.Proc.uuid(),
      note: if(is_binary(params["note"]), do: params["note"])
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp public(%ProjectCreationRequest{} = request) do
    %{
      "id" => request.id,
      "status" => request.status,
      "name" => request.requested_name,
      "reason" => request.reason,
      "requester" => person(request.requester_user),
      "lead" => person(request.requested_lead_user),
      "decided_by" => person(request.decided_by_user),
      "decided_at" => request.decided_at,
      "decision_note" => request.decision_note,
      "created_project_id" => request.created_project_id,
      "created_at" => request.created_at
    }
  end

  defp person(%User{} = user), do: %{"id" => user.id, "name" => user.name, "email" => user.email}
  defp person(_user), do: nil

  defp error(%Ecto.Changeset{} = changeset),
    do:
      {:error, 422, "invalid_request", gettext("Check the Agent Swarm name and reason."),
       %{
         "fields" =>
           Ecto.Changeset.traverse_errors(
             changeset,
             &BridgeForTeamsWeb.Dashboard.CoreComponents.translate_error/1
           )
       }}

  defp error(:forbidden),
    do:
      {:error, 403, "forbidden",
       gettext("Only organization owners can approve or reject Agent Swarm requests."), %{}}

  defp error(:not_found),
    do: {:error, 404, "not_found", gettext("Request not found."), %{}}

  defp error(:org_not_found),
    do: {:error, 404, "org_not_found", gettext("Organization not found."), %{}}

  defp error(:swarm_governance_off),
    do:
      {:error, 409, "swarm_governance_off",
       gettext("Agent Swarm requests are used only under strict Agent Swarm governance."), %{}}

  defp error(:invalid_lead),
    do:
      {:error, 422, "invalid_lead", gettext("The lead must be an active organization member."),
       %{"fields" => %{"lead_user_id" => [gettext("is invalid")]}}}

  defp error(:too_many_pending),
    do:
      {:error, 409, "too_many_pending_requests",
       gettext("You already have 5 requests waiting. Wait for a decision, or cancel one."),
       %{"limit" => ProjectCreationRequests.max_pending_per_member()}}

  defp error(:org_pending_full),
    do:
      {:error, 409, "org_pending_requests_full",
       gettext("This organization has too many requests waiting. Try again later."), %{}}

  defp error(:request_not_pending),
    do: {:error, 409, "request_not_pending", gettext("This request was already decided."), %{}}

  defp error(:effective_target_limit_exceeded),
    do: BridgeForTeamsWeb.DashboardProjects.effective_target_limit_error()

  defp error(:lead_not_member),
    do:
      {:error, 409, "lead_not_member",
       gettext("The requested lead is no longer an organization member. Reject this request."),
       %{}}

  defp error(_reason),
    do:
      {:error, 500, "write_failed", gettext("Could not save the request. Please try again."), %{}}

  defp preload(request),
    do:
      BridgeForTeams.Repo.preload(request, [
        :requester_user,
        :requested_lead_user,
        :decided_by_user
      ])
end
