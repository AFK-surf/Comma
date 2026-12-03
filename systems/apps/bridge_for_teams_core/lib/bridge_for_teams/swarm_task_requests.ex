defmodule BridgeForTeams.SwarmTaskRequests do
  @moduledoc "Live CFT authority and Task creation for requests from Comma."

  alias BridgeForTeams.{
    Agents,
    Cmft,
    Conversations,
    InboundPrincipals,
    Memberships,
    PersonalBridge,
    Projects
  }

  alias BridgeForTeams.Salix.Client

  @doc """
  Checks CFT's live authority for `request`: `{:ok, %{dashboard_url:, cmft:}}`,
  where `cmft` says the Swarm runs its Router on CMFT (`full`). While the
  Swarm's inbound whitelist is on, only an org owner or an explicit grant
  holder may send (`{:error, :inbound_whitelist_denied}`,
  `InboundPrincipals.authorize_sender/2`).
  """
  def verify(request, purpose) when purpose in [:dispatch, :report] do
    with {:ok, project} <- authorized_project(request),
         :ok <- InboundPrincipals.authorize_sender(project, request.bft_user_id),
         :ok <- execution_mode(project, purpose) do
      {:ok,
       %{
         dashboard_url: dashboard_url(project, Map.get(request, :org_slug)),
         cmft: cmft_full?(project)
       }}
    end
  end

  def lookup(%{id: id, salix_group_id: group}) do
    Client.call_optional(:lookup_swarm_request_task_conversation, [group, id])
  end

  @doc """
  Creates the Cloud Task of a request, or, for a Swarm whose Router runs on
  CMFT (`full`), answers `%{"handoff" => "cmft"}`: Comma then sends the
  request to the Swarm's CMFT machine itself (`CommaWeb.CmftSwarmRequests`).
  A CMFT request creates no Cloud Task and charges no Cloud execution.
  """
  def dispatch(request) do
    with {:ok, project} <- authorized_project(request),
         :ok <- InboundPrincipals.authorize_sender(project, request.bft_user_id),
         :ok <- execution_mode(project, :dispatch) do
      if cmft_full?(project),
        do: {:ok, %{"handoff" => "cmft"}},
        else: create_cloud_task(project, request)
    end
  end

  defp create_cloud_task(project, request) do
    with {:ok, router} <- Agents.current_router(project) do
      Conversations.create_project_task_conversation(
        project,
        router,
        %{"title" => request.title, "content" => request.content},
        actor_user_id: request.bft_user_id,
        request_id: "swarm-request:" <> request.id,
        swarm_task_request_id: request.id
      )
    end
  end

  defp authorized_project(request) do
    with :ok <- verify_source(request),
         {:ok, _role} <-
           PersonalBridge.personal_project_role(
             request.org_id,
             request.project_id,
             request.bft_user_id
           ),
         {:ok,
          %{org_id: org_id, salix_group_id: group_id, status: "active", archived_at: nil} =
            project} <-
           Projects.get_project(request.project_id),
         true <- org_id == request.org_id and group_id == request.salix_group_id,
         # Nobody sends work to a `"privacy"` Swarm, its org owner included.
         true <- project.kind in Memberships.conversable_kinds("owner") do
      {:ok, project}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp verify_source(%{source_kind: "personal_link"} = request) do
    with {:ok, %{allow_personal_to_cft: true, bft_user_id: user}} <-
           PersonalBridge.verify_personal_recipient(%{
             org_id: request.org_id,
             membership_id: request.membership_id,
             personal_link_version: request.personal_link_version,
             comma_user_id: request.requester_user_id
           }),
         true <- user == request.bft_user_id do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp verify_source(%{source_kind: "team_binding"} = request) do
    with {:ok, %{membership_id: membership, team_binding: binding}} <-
           PersonalBridge.personal_member_context(request.org_id, request.bft_user_id),
         true <- membership == request.membership_id,
         true <-
           binding == %{
             binding_id: request.binding_id,
             binding_version: request.binding_version,
             comma_user_id: request.requester_user_id,
             team_workspace_id: request.workspace_id
           } do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp verify_source(_request), do: {:error, :forbidden}

  defp execution_mode(_project, :report), do: :ok
  defp execution_mode(%{execution_mode: "cloud"}, :dispatch), do: :ok

  # CMFT workers_only keeps the Router in Cloud (#6022).
  defp execution_mode(%{execution_mode: "cmft", cmft_workspace_mode: "workers_only"}, :dispatch),
    do: :ok

  # CMFT full runs the Router on the Swarm's machine. A bound Monoid workspace
  # uses its own credentials. Without one, only L4ES stations with a hosted
  # subscription Profile that is enabled and not rate limited may run it.
  defp execution_mode(%{execution_mode: "cmft"} = project, :dispatch) do
    if is_binary(project.cmft_workspace_device_id) and project.cmft_workspace_device_id != "" do
      :ok
    else
      case Cmft.eligible_station_ids(project.id, online_station_ids: :any, require_quota: true) do
        [_ | _] -> :ok
        [] -> {:error, :cmft_profile_unavailable}
        {:error, _} -> {:error, :bft_subsystem_unavailable}
      end
    end
  end

  defp execution_mode(_project, :dispatch), do: {:error, :forbidden}

  defp cmft_full?(%{execution_mode: "cmft", cmft_workspace_mode: mode}),
    do: mode != "workers_only"

  defp cmft_full?(_project), do: false

  defp dashboard_url(project, org_slug) when is_binary(org_slug) do
    case SystemsRuntime.get_env(:bridge_for_teams_web, :public_base_url) do
      base when is_binary(base) and base != "" ->
        String.trim_trailing(base, "/") <> "/orgs/#{org_slug}/projects/#{project.slug}/tasks"

      _ ->
        nil
    end
  end

  defp dashboard_url(_project, _org_slug), do: nil
end
