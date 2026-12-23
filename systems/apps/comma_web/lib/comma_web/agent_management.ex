defmodule CommaWeb.AgentManagement do
  @moduledoc """
  Comma composition of the agent-management ports.

  New Workers follow the platform model, or take the catalog model the Router
  chose. Internal Workers take the Workspace's VM settings. Existing Workers
  keep their choice. A Task's Worker Session can take its own catalog model, or
  a runtime model when the Task runs on a station. A Team Workspace takes and
  runs only the models its organization allows (`Comma.TeamModelPolicy`).

  On top of that, platform credentials serve only the models the billing
  account's hosted model allowance allows (`SalixAgent.HostedModelPolicy`,
  docs/billing-models.md#hosted-model-allowance): a followed platform model,
  a kept choice or a Session's choice outside it runs the allowance's
  default model. The Tenant's own Profiles (BYOK, BYOA, BYOS) are not
  limited. A Team Workspace's catalog choices run on platform keys, so the
  allowance limits them too.
  """
  @behaviour SalixAgent.AgentManagement.Ports

  alias Comma.TeamModelPolicy
  alias SalixAgent.HostedModelPolicy

  defdelegate project_id(scope), to: Salix.Bindings.AgentManagement

  # A BridgeForTeams org has a default Task model above its Groups, and so
  # has the org of a Team Workspace (`Comma.TeamModelPolicy`). A standard
  # Workspace's Group has its own (Settings > Models) or none.
  # A default that the hosted model allowance does not allow gives way to
  # its default model; nil (the platform model) is governed when it runs.
  def default_task_model(scope) do
    default =
      case team_policy(scope) do
        {:ok, policy} ->
          {:ok, TeamModelPolicy.default_for(policy, "worker"), true}

        :not_team ->
          with {:ok, default} <- Salix.Bindings.AgentManagement.default_task_model(scope),
               do: {:ok, default, false}

        {:error, _reason} = error ->
          error
      end

    with {:ok, choice, team?} when not is_nil(choice) <- default do
      HostedModelPolicy.govern_with(fn -> hosted_policy(scope) end, choice,
        role: "worker",
        platform_catalog: team?
      )
    else
      {:ok, nil, _team?} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  # A Team Workspace runs only the models its org allows
  # (`Comma.TeamModelPolicy.govern/3`), whatever an Agent or a Session chose
  # before the org changed its policy. Other Groups run their choice. Then
  # every Group runs platform credentials only on the models its billing
  # account's hosted model allowance allows (`SalixAgent.HostedModelPolicy`).
  # An allowance that cannot be read stops an execution and leaves a
  # displayed choice as it is.
  def govern_model(scope, choice, context) do
    governed =
      case team_policy(scope) do
        {:ok, policy} ->
          with {:ok, governed} <- TeamModelPolicy.govern(policy, choice, context),
               do: {:ok, execution_choice(governed, context), true}

        :not_team ->
          if workspace_for(scope) == :other_product,
            do: :other_product,
            else: {:ok, choice, false}

        {:error, _reason} = error ->
          error
      end

    case governed do
      {:ok, governed, team?} ->
        case HostedModelPolicy.govern_with(fn -> hosted_policy(scope) end, governed,
               role: context[:role],
               platform_catalog: team?
             ) do
          {:error, _reason} = error ->
            if context[:purpose] == :selection, do: {:ok, governed}, else: error

          result ->
            result
        end

      # A CFT swarm: its organization's override or class
      # (`Salix.Bindings.AgentManagement.govern_model/3`).
      :other_product ->
        Salix.Bindings.AgentManagement.govern_model(scope, choice, context)

      {:error, _reason} = error ->
        error
    end
  end

  # The hosted model allowance of the Group's billing account.
  defp hosted_policy(scope) do
    case group_for(scope) do
      {:ok, group} -> HostedModelPolicy.for_group(group)
      {:error, :not_found} -> {:ok, HostedModelPolicy.unrestricted()}
      {:error, _reason} -> {:error, :hosted_model_policy_unavailable}
    end
  end

  # Route Team catalog choices through platform credentials after policy
  # checks. The stored choice and its display keep the catalog model.
  # Team catalog choices run on org-credit-funded platform keys, so
  # `allow_paid` (which only gates tenant API keys) is intentionally dropped here.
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
             :ok <- hosted_choice(scope, choice, TeamModelPolicy.team?(workspace)),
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
           if(Map.keys(choice) -- ~w(kind model reasoning_effort allow_paid) == [],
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

  # A Session's new choice that platform credentials would serve must be in
  # the hosted model allowance (`model_not_in_plan`).
  defp hosted_choice(scope, choice, team?) do
    if HostedModelPolicy.platform_model(choice, platform_catalog: team?) == :not_platform do
      :ok
    else
      with {:ok, policy} <- hosted_policy(scope) do
        if HostedModelPolicy.allows_choice?(policy, choice, platform_catalog: team?),
          do: :ok,
          else: {:error, :model_not_in_plan}
      end
    end
  end

  # A standard Workspace has no model governance: its Router may choose every
  # model. A Team Workspace's Router may choose only those its org allows.
  # Either way the Router lists a platform-served model only when the hosted
  # model allowance allows it, so a QCC `gpt-6.1-terra` override falls back
  # (`SalixAgent.VoiceCuaModel`).
  def model_filter(scope) do
    case workspace_for(scope) do
      {:ok, workspace} ->
        team? = TeamModelPolicy.team?(workspace)

        filter =
          if team?,
            do: TeamModelPolicy.model_filter(workspace["org_model_policy"]),
            else: &Function.identity/1

        {:ok,
         HostedModelPolicy.model_filter_result(hosted_policy(scope), filter,
           platform_catalog: team?
         )}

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
