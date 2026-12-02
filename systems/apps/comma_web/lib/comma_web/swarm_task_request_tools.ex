defmodule CommaWeb.SwarmTaskRequestTools do
  @moduledoc """
  Let a Workspace owner send to a Swarm in a direct Router turn.

  The Comma message adapter marks messages from full sessions. Salix seals that
  fact with the writer and source ID. Only those current Home inputs can act
  here. A target reference binds the organization and Swarm selected from the
  live list to this owner and Workspace. The product seals and verifies it with
  its existing auth key so model-supplied IDs cannot change the destination.
  Submission still checks current CFT authority.
  """

  alias Comma.{SwarmTaskRequests, Workspaces}
  alias CommaWeb.{TeamWorkspaceAdminAuth, TrustedPrincipal}
  alias SalixAgent.ToolCallProvenance
  alias SalixIM.GroupDirectory

  @salt "comma-swarm-task-target-v1"
  @reference_age 60 * 60

  def targets(ctx) do
    with {:ok, owner, workspace, _ids} <- owner_interaction(ctx) do
      targets(owner, workspace)
    end
  end

  def send_request(%{"kind" => "cft_swarm", "target_ref" => ref} = args, ctx)
      when is_binary(ref) and byte_size(ref) in 1..512 and
             not is_map_key(args, "workspace_id") and not is_map_key(args, "grant_id") do
    with {:ok, owner, workspace, sources} <- owner_interaction(ctx),
         {:ok, org, project} <- open_target(ref, owner, workspace["id"]),
         {:ok, request} <-
           SwarmTaskRequests.submit(owner, workspace, %{
             "org_id" => org,
             "project_id" => project,
             "title" => args["title"],
             "content" => args["content"],
             "client_request_id" => request_key(sources, org, project)
           }) do
      {:ok, %{"status" => "sent", "request_id" => request.id, "request_status" => request.status}}
    end
  end

  def send_request(_args, _ctx), do: {:error, :invalid_swarm_request}

  defp targets(owner, workspace) do
    with {:ok, organizations} <- SwarmTaskRequests.targets(owner, workspace) do
      {:ok,
       for organization <- organizations, swarm <- organization.swarms do
         %{
           "kind" => "cft_swarm",
           "org_name" => organization.org_name,
           "swarm_name" => swarm.name,
           "payer" => "organization",
           "target_ref" =>
             seal_target(owner, workspace["id"], organization.org_id, swarm.swarm_id)
         }
       end}
    end
  end

  defp owner_interaction(%{group_id: group, agent_id: agent, runtime_kind: :internal} = ctx)
       when is_binary(group) and is_binary(agent) do
    origins = ToolCallProvenance.origins(ctx)
    source_ids = ToolCallProvenance.source_ids(ctx)

    with true <- source_ids != [],
         true <- Enum.sort(Enum.map(origins, & &1["source_message_id"])) == Enum.sort(source_ids),
         [first | _] <- origins,
         {:comma_user, owner} <- TrustedPrincipal.from_origin(first),
         {:ok, %{"router_agent_id" => ^agent, "router_conversation_id" => home}}
         when is_binary(home) <- GroupDirectory.get_group(group),
         true <- Enum.all?(origins, &direct_owner?(&1, group, home, owner)),
         {:ok, _principal} <- TeamWorkspaceAdminAuth.verified_principal(owner, "comma_agent"),
         {:ok, %{"id" => workspace_id}} <- Workspaces.get_by_group(group),
         {:ok, workspace} <-
           Workspaces.authorize_capability(
             %{"id" => owner},
             %{},
             workspace_id,
             :cft_swarm_requests
           ) do
      {:ok, owner, workspace, source_ids}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp owner_interaction(_ctx), do: {:error, :forbidden}

  defp direct_owner?(
         %{
           "provider" => "internal",
           "source_actor_type" => "user",
           "conversation_kind" => "user_chat",
           "agent_group_id" => group,
           "conversation_id" => home,
           "owner_comma_interaction_v1" => true,
           "principal_ref" => %{"namespace" => "comma_user", "subject_id" => owner}
         } = origin,
         group,
         home,
         owner
       ) do
    TrustedPrincipal.human_authored?(origin) and
      TrustedPrincipal.from_origin(origin) == {:comma_user, owner}
  end

  defp direct_owner?(_origin, _group, _home, _owner), do: false

  defp seal_target(owner, workspace, org, project),
    do: Plug.Crypto.encrypt(secret(), @salt, [owner, workspace, org, project])

  defp open_target(ref, owner, workspace) do
    case Plug.Crypto.decrypt(secret(), @salt, ref, max_age: @reference_age) do
      {:ok, [^owner, ^workspace, org, project]} -> {:ok, org, project}
      _ -> {:error, :invalid_swarm_target}
    end
  end

  defp secret, do: Keyword.fetch!(SystemsRuntime.get_env(:comma_core, :auth, []), :secret)

  defp request_key(sources, org, project) do
    identity = Jason.encode!([Enum.sort(sources), org, project])
    "swarm-router:" <> Base.url_encode64(:crypto.hash(:sha256, identity), padding: false)
  end
end
