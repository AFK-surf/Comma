defmodule BridgeForTeams.AlwaysOnSandboxes do
  @moduledoc """
  The CFT view of always-on sandbox leases. Checks live CFT roles before
  calling Salix, and projects the organization roster without workspace or
  task identities.
  """

  import Ecto.Query

  alias BridgeForTeams.{Conversations, Memberships, Observability, Orgs, Projects, Repo}
  alias BridgeForTeams.Salix.Erpc
  alias BridgeForTeams.Schema.Project
  alias SalixStore.{CodingSandboxes, StationMembers}
  alias SalixWeb.CodingSandboxes.Keepalive

  @read_timeout 3_000

  def task_status(slug, project_id, task_id, actor) do
    with {:ok, tenant, project} <- task_scope(slug, project_id, actor),
         :ok <- require_task(project, task_id),
         {:ok, spec} <- task_sandbox(tenant, project.salix_group_id, task_id),
         %{"limit" => limit, "occupied" => occupied} <-
           Erpc.call(CodingSandboxes, :always_on_usage, [tenant, 1],
             hint: tenant,
             timeout: @read_timeout
           ) do
      {:ok,
       %{
         "has_sandbox" => spec != nil,
         "eligible" => eligible?(spec),
         "keepalive_until" => expiry(spec),
         "can_manage" => StationMembers.manager?(tenant, project.salix_group_id, actor),
         "quota" => %{"limit" => limit, "occupied" => occupied}
       }}
    end
  end

  def set_task(slug, project_id, task_id, days, actor) do
    with {:ok, tenant, project} <- task_scope(slug, project_id, actor) do
      result =
        with :ok <- validate_days(days),
             :ok <- require_manager(tenant, project.salix_group_id, actor),
             :ok <- require_task(project, task_id) do
          Erpc.call(Keepalive, :set, [project.salix_group_id, task_id, days, [actor: actor]],
            hint: project.salix_group_id
          )
        end

      audit_task(result, project, actor, task_id, "always_on.set", %{"days" => days})
    end
  end

  def release_task(slug, project_id, task_id, actor) do
    with {:ok, tenant, project} <- task_scope(slug, project_id, actor) do
      result =
        with :ok <- require_manager(tenant, project.salix_group_id, actor),
             :ok <- require_task(project, task_id) do
          Erpc.call(Keepalive, :set, [project.salix_group_id, task_id, false],
            hint: project.salix_group_id
          )
        end

      audit_task(result, project, actor, task_id, "always_on.released", %{})
    end
  end

  def org_usage(slug, actor) do
    with {:ok, org, role} <- org_scope(slug, actor),
         :ok <- require_org_admin(role),
         %{"limit" => limit, "occupied" => occupied, "workloads" => rows} <-
           Erpc.call(Keepalive, :usage, [org.salix_tenant_id],
             hint: org.salix_tenant_id,
             timeout: @read_timeout
           ) do
      groups = for %{"kind" => "coding_sandbox", "group_id" => group} <- rows, do: group
      projects = Repo.all(org_projects(org.id, groups))
      roles = Memberships.project_roles(Enum.map(projects, & &1.id), actor)
      projects_by_group = Map.new(projects, &{&1.salix_group_id, &1})

      {:ok,
       %{
         "limit" => limit,
         "occupied" => occupied,
         "workloads" => Enum.map(rows, &public_row(&1, projects_by_group, roles))
       }}
    end
  end

  def release_workload(slug, workload_id, actor) do
    with {:ok, org, role} <- org_scope(slug, actor) do
      tenant = org.salix_tenant_id

      with :ok <- require_org_admin(role),
           {:ok, workload} <- Erpc.call(CodingSandboxes, :get, [workload_id], hint: tenant),
           true <- CodingSandboxes.seat_of?(workload, tenant) do
        project = workload_project(org, workload)

        result =
          with :ok <- require_workload_manager(project, actor),
               {:ok, released} <-
                 Erpc.call(Keepalive, :release_workload, [tenant, workload_id], hint: tenant) do
            {:ok, %{"released" => released}}
          else
            {:error, :not_found} -> {:error, :workload_not_found}
            {:error, _} = error -> error
          end

        metadata = if project, do: %{"project_id" => project.id}, else: %{}
        audit_workload(result, org, actor, workload_id, metadata)
      else
        {:error, :org_admin_required} = error ->
          id = binary_part(workload_id, 0, min(byte_size(workload_id), 128))
          audit_workload(error, org, actor, String.replace_invalid(id, ""), %{})

        false ->
          {:error, :workload_not_found}

        {:error, :not_found} ->
          {:error, :workload_not_found}

        {:error, _} = error ->
          error
      end
    end
  end

  defp workload_project(org, %{kind: "coding_sandbox", spec: %{"group_id" => group}}) do
    Repo.one(org_projects(org.id, [group]))
  end

  defp workload_project(_org, _workload), do: nil

  defp require_workload_manager(nil, _actor), do: :ok

  defp require_workload_manager(%Project{id: project_id}, actor) do
    if match?({:ok, "admin"}, Memberships.project_role(project_id, actor)),
      do: :ok,
      else: {:error, :keepalive_forbidden}
  end

  defp audit_task(result, project, actor, task_id, action, metadata) do
    metadata = Map.merge(metadata, %{"project_id" => project.id, "task_id" => task_id})
    audit(result, project.org_id, actor, action, "task", task_id, metadata)
  end

  defp audit_workload(result, org, actor, workload_id, metadata) do
    metadata =
      case result do
        {:ok, %{"released" => released}} -> Map.put(metadata, "released", released)
        _ -> metadata
      end

    audit(result, org.id, actor, "always_on.released", "coding_sandbox", workload_id, metadata)
  end

  defp audit(result, org_id, actor, action, type, id, metadata) do
    attrs = %{
      org_id: org_id,
      actor_user_id: actor,
      action: action,
      resource_type: type,
      resource_id: id,
      metadata: metadata
    }

    case result do
      {:ok, _} ->
        Observability.record_audit(attrs)

      {:error, reason} when reason in [:org_admin_required, :keepalive_forbidden] ->
        Observability.record_write_attempt(Map.merge(attrs, %{result: "denied", reason: reason}))

      _ ->
        :ok
    end

    result
  end

  defp org_scope(slug, actor) do
    with {:ok, %{status: "active", salix_tenant_id: tenant} = org} when is_binary(tenant) <-
           Orgs.get_org_by_slug(slug),
         {:ok, role} <- Memberships.org_role(org.id, actor) do
      {:ok, org, role}
    else
      _ -> {:error, :org_not_found}
    end
  end

  defp task_scope(slug, project_id, actor) do
    with {:ok, org, _role} <- org_scope(slug, actor),
         {:ok, project_id} <- Ecto.UUID.cast(project_id),
         {:ok, %{org_id: org_id, status: "active", archived_at: nil} = project}
         when org_id == org.id <- Projects.get_project(project_id),
         {:ok, _role} <- Memberships.project_role(project.id, actor) do
      case project.kind do
        kind when kind in ~w(standard cxo) -> {:ok, org.salix_tenant_id, project}
        "privacy" -> {:error, :keepalive_disallowed_in_privacy_swarm}
      end
    else
      {:error, :org_not_found} = error -> error
      _ -> {:error, :project_not_found}
    end
  end

  defp require_manager(tenant, group, actor) do
    if StationMembers.manager?(tenant, group, actor),
      do: :ok,
      else: {:error, :keepalive_forbidden}
  end

  defp require_org_admin(role) when role in ~w(owner admin), do: :ok
  defp require_org_admin(_role), do: {:error, :org_admin_required}

  defp validate_days(days) when is_integer(days) and days in 1..30, do: :ok
  defp validate_days(_days), do: {:error, :invalid_days}

  defp require_task(project, task_id) do
    case Conversations.get_project_conversation(project, task_id) do
      {:ok, %{"kind" => "agent_task"}} -> :ok
      {:ok, _} -> {:error, :task_not_found}
      {:error, :not_found} -> {:error, :task_not_found}
      {:error, _} = error -> error
    end
  end

  defp task_sandbox(tenant, group, task) do
    case Erpc.call(CodingSandboxes, :get_by_conversation, [tenant, task],
           hint: group,
           timeout: @read_timeout
         ) do
      {:ok, %{kind: "coding_sandbox", spec: %{"group_id" => ^group} = spec}} -> {:ok, spec}
      {:ok, _other} -> {:ok, nil}
      {:error, :not_found} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  defp eligible?(nil), do: false

  defp eligible?(spec),
    do:
      spec["state"] in ~w(starting ready) and spec["end"] != true and
        spec["stopping_for_idle"] != true

  defp expiry(%{"keepalive_until" => until} = spec) when is_integer(until) do
    if spec["state"] in ~w(starting ready) and until > SystemsClock.system_time(:millisecond) do
      until |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    end
  end

  defp expiry(_spec), do: nil

  defp org_projects(org_id, groups) do
    from(p in Project, where: p.org_id == ^org_id and p.salix_group_id in ^groups)
  end

  defp public_row(row, projects, roles) do
    fields = Map.take(row, ~w(workload_id state keepalive_until started_at task_count))

    case row["kind"] == "coding_sandbox" && projects[row["group_id"]] do
      %Project{} = project ->
        role = roles[project.id]

        fields =
          Map.merge(fields, %{"source_kind" => "agent_swarm", "can_release" => role == "admin"})

        if role && project.status == "active" && is_nil(project.archived_at) &&
             Memberships.conversations_readable?(project) do
          Map.merge(fields, %{"label" => project.name, "project_slug" => project.slug})
        else
          Map.put(fields, "label", "Agent Swarm")
        end

      _ ->
        Map.merge(fields, %{
          "source_kind" => "team_workspace",
          "label" => "Team Workspace",
          "can_release" => true
        })
    end
  end
end
