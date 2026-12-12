defmodule CommaWeb.AgentManagement do
  @moduledoc """
  Comma composition of the agent-management ports.

  New Workers follow the platform model, or take the catalog model the Router
  chose. Internal Workers take the Workspace's VM settings. Existing Workers
  keep their choice. A Task's Worker Session can take its own catalog model, or
  a runtime model when the Task runs on a station. A Team Workspace takes and
  runs only the models its organization allows (`Comma.TeamModelPolicy`).
  """
  @behaviour SalixAgent.AgentManagement.Ports

  alias Comma.TeamModelPolicy

  defdelegate project_id(scope), to: Salix.Bindings.AgentManagement

  # A BridgeForTeams org has a default Task model above its Groups, and so
  # has the org of a Team Workspace (`Comma.TeamModelPolicy`). A standard
  # Workspace's Group has its own (Settings > Models) or none.
  def default_task_model(scope) do
    case team_policy(scope) do
      {:ok, policy} -> {:ok, TeamModelPolicy.default_for(policy, "worker")}
      :not_team -> Salix.Bindings.AgentManagement.default_task_model(scope)
      {:error, _reason} = error -> error
    end
  end

  # A Team Workspace runs only the models its org allows
  # (`Comma.TeamModelPolicy.govern/3`), whatever an Agent or a Session chose
  # before the org changed its policy. Other Groups run their choice.
  def govern_model(scope, choice, context) do
    case team_policy(scope) do
      {:ok, policy} ->
        with {:ok, governed} <- TeamModelPolicy.govern(policy, choice, context),
             do: {:ok, execution_choice(governed, context)}

      :not_team ->
        {:ok, choice}

      {:error, _reason} = error ->
        error
    end
  end

  # Route Team catalog choices through platform credentials after policy
  # checks. The stored choice and its display keep the catalog model.
  defp execution_choice(%{"kind" => "catalog"} = choice, %{purpose: :execution}) do
    if SalixAgent.ModelChoice.platform?(choice) do
      choice
    else
      choice
      |> Map.take(~w(model reasoning_effort))
      |> Map.merge(%{"kind" => "platform", "tier" => "worker"})
    end
  end

  defp execution_choice(choice, _context), do: choice

  def internal_worker(scope, model, create) do
    case workspace_for(scope) do
      {:ok, workspace} ->
        with :ok <- TeamModelPolicy.check(workspace, model),
             do: workspace_worker(scope, model, create)

      :other_product ->
        Salix.Bindings.AgentManagement.internal_worker(scope, model, create)

      error ->
        error
    end
  end

  def session_model(scope, choice) do
    case workspace_for(scope) do
      # An internal Session runs a catalog choice or the platform model; a
      # Session on a station runs a runtime choice. A Team Workspace's
      # choice must be one its org allows.
      {:ok, workspace} ->
        kinds =
          if scope[:runs_on],
            do: ["runtime"],
            else: ["catalog", "platform"]

        # A Team Workspace's catalog choice runs on platform keys
        # (`execution_choice/2`); a standard Workspace's on its own Profiles.
        with true <- choice["kind"] in kinds || {:error, :invalid_model_configuration},
             {:ok, choice} <- task_choice(workspace, choice),
             do:
               SalixAgent.ModelChoice.choose(choice, scope.tenant_id,
                 served: not TeamModelPolicy.team?(workspace),
                 account_id: scope[:account_id]
               )

      :other_product ->
        Salix.Bindings.AgentManagement.session_model(scope, choice)

      error ->
        error
    end
  end

  defp task_choice(%{"kind" => "team"} = workspace, %{"kind" => "catalog"} = choice) do
    with {:ok, choice} <-
           if(Map.keys(choice) -- ~w(kind model reasoning_effort) == [],
             do: TeamModelPolicy.task_choice(workspace["org_model_policy"], choice),
             else: {:ok, choice}
           ),
         :ok <- TeamModelPolicy.check(workspace, choice),
         {:ok, _, _, _} <- SalixAgent.AccountPool.platform_key(choice["model"]) do
      {:ok, choice}
    end
  end

  defp task_choice(workspace, choice) do
    with :ok <- TeamModelPolicy.check(workspace, choice), do: {:ok, choice}
  end

  # A standard Workspace has no model governance: its Router may choose every
  # model. A Team Workspace's Router may choose only those its org allows.
  def model_filter(scope) do
    case workspace_for(scope) do
      {:ok, workspace} ->
        if TeamModelPolicy.team?(workspace),
          do: {:ok, TeamModelPolicy.model_filter(workspace["org_model_policy"])},
          else: SalixAgent.AgentManagement.Ports.no_model_filter()

      :other_product ->
        Salix.Bindings.AgentManagement.model_filter(scope)

      error ->
        error
    end
  end

  # A Comma Workspace's Tasks run on its Group's Task agent.
  def task_worker(scope) do
    case workspace_for(scope) do
      {:ok, _workspace} -> SalixAgent.TaskAgent.ensure(scope)
      :other_product -> Salix.Bindings.AgentManagement.task_worker(scope)
      error -> error
    end
  end

  @doc """
  The Agent that runs a Task Comma starts for a Workspace, such as a mail
  draft or a desktop meeting recording: its Group's Task agent
  (`SalixAgent.TaskAgent`).
  """
  def workspace_task_agent(workspace) do
    SalixAgent.TaskAgent.ensure(%{
      tenant_id: workspace["salix_tenant_id"],
      group_id: workspace["default_group_id"]
    })
  end

  def user_context(scope) do
    case group_for(scope) do
      {:ok, %{"purpose" => "collaboration"}} ->
        {:ok, SalixAgent.AgentManagement.Ports.no_user_context()}

      _ ->
        case workspace_for(scope) do
          {:ok, workspace} ->
            {:ok, Comma.Accounts.agent_context(workspace["owner_user_id"], workspace["id"])}

          :other_product ->
            Salix.Bindings.AgentManagement.user_context(scope)

          error ->
            error
        end
    end
  end

  defp workspace_for(scope) do
    with {:ok, group} <- group_for(scope) do
      case group["billing_owner"] do
        %{"surface" => "comma", "product_owner_type" => "workspace", "product_owner_id" => id} ->
          workspace(id, group, scope)

        _ ->
          # Legacy organization-paid Collaborative Task Groups name their host.
          case CommaWeb.SalixClient.collaboration_host_workspace_id(group) do
            {:ok, id} -> workspace(id, group, scope)
            {:error, :not_found} -> :other_product
          end
      end
    end
  end

  defp team_policy(scope) do
    case group_for(scope) do
      {:ok,
       %{
         "purpose" => "collaboration",
         "billing_owner" => %{
           "surface" => "bridge",
           "product_owner_type" => "organization",
           "host_workspace_id" => id
         }
       }} ->
        active_host_team_policy(id, scope.tenant_id)

      {:ok,
       %{
         "billing_owner" => %{
           "surface" => "comma",
           "product_owner_type" => "workspace",
           "product_owner_id" => id,
           "billing_account_id" => account
         }
       } = group} ->
        case {BillingCore.TeamWorkspacePools.team_workspace_account?(account), group["purpose"]} do
          {true, "collaboration"} -> active_host_team_policy(id, scope.tenant_id)
          {true, _} -> TeamModelPolicy.for_workspace(id, scope.tenant_id)
          {false, _} -> :not_team
        end

      {:ok, _group} ->
        :not_team

      {:error, :not_found} ->
        :not_team

      {:error, _reason} = error ->
        error
    end
  end

  defp active_host_team_policy(id, tenant_id) do
    case Comma.Workspaces.get(id) do
      {:ok, %{"status" => "active"}} -> TeamModelPolicy.for_workspace(id, tenant_id)
      _ -> {:error, :host_workspace_inactive}
    end
  end

  defp group_for(scope) do
    case Salix.Control.Groups.get(scope.group_id, scope.tenant_id) do
      {:ok, group} ->
        {:ok, group}

      {:error, :not_found} ->
        case Salix.Control.Groups.get(scope.group_id) do
          {:ok, %{"tenant_id" => tenant_id, "purpose" => "collaboration"} = group}
          when tenant_id == scope.tenant_id ->
            {:ok, group}

          _ ->
            {:error, :not_found}
        end

      error ->
        error
    end
  end

  defp workspace(id, group, scope) do
    with {:ok, workspace} <- Comma.Workspaces.get(id),
         true <-
           workspace["salix_tenant_id"] == scope.tenant_id and
             (workspace["default_group_id"] == scope.group_id or
                (group["purpose"] == "collaboration" and
                   get_in(group, ["billing_owner", "home_group_id"]) ==
                     workspace["default_group_id"])) do
      {:ok, workspace}
    else
      false -> {:error, :worker_default_unavailable}
      {:error, :not_found} -> {:error, :worker_default_unavailable}
    end
  end

  defp workspace_worker(_scope, nil, create), do: create.(%{})

  # The settings path's check (`SalixAgent.ModelChoice.choose/2`): the effort
  # must be one of the model's efforts and a pinned Profile must serve the
  # model. The Worker stores the choice itself.
  defp workspace_worker(scope, %{"kind" => "catalog"} = choice, create) do
    with {:ok, model} <- SalixAgent.ModelChoice.choose(choice, scope.tenant_id) do
      create.(%{"model" => model})
    end
  end

  defp workspace_worker(_scope, _model, _create), do: {:error, :invalid_model_configuration}
end
