defmodule BridgeForTeams.Triage do
  @moduledoc """
  Org-scoped router agent and group-triage scope lookups for BridgeForTeams.
  """

  import Ecto.Query

  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias BridgeForTeams.{Agents, Orgs, Projects, Repo}
  alias SalixStore.{AgentPGStore, CasRecord, Keys}

  @scope_max_concurrency 8

  @type org_ref :: Organization.t() | Ecto.UUID.t()

  @doc """
  Resolves the active product `{project_id, agent_id}` for a Salix Group Triage
  batch (`SalixIM.Ports.GroupTriageScope`). Fail-closed: returns `:none` when
  the organization or project is inactive/archived, or when the Router agent is
  missing or archived in Salix.
  """
  @spec resolve_scope(String.t(), String.t(), String.t()) ::
          {:ok, %{project_id: String.t(), agent_id: String.t()}} | :none
  def resolve_scope(tenant_id, group_id, router_agent_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(router_agent_id) and router_agent_id != "" do
    query =
      from(o in Organization,
        join: p in Project,
        on: p.org_id == o.id,
        join: a in Agent,
        on: a.project_id == p.id,
        where:
          o.salix_tenant_id == ^tenant_id and
            o.status == "active" and
            p.salix_group_id == ^group_id and
            p.status == "active" and
            is_nil(p.archived_at) and
            a.salix_agent_id == ^router_agent_id and
            a.role == "router",
        select: %{project_id: p.id, agent_id: a.id},
        limit: 1
      )

    with %{project_id: project_id, agent_id: agent_id} <- Repo.one(query),
         {:ok, %{record: %{"tenant_id" => ^tenant_id, "group_id" => ^group_id} = record}} <-
           AgentPGStore.read_config(router_agent_id),
         false <- Map.has_key?(record, "archived_at") do
      {:ok, %{project_id: project_id, agent_id: agent_id}}
    else
      _missing_or_inactive -> :none
    end
  rescue
    _exception -> :none
  catch
    _kind, _reason -> :none
  end

  def resolve_scope(_tenant_id, _group_id, _router_agent_id), do: :none

  @doc """
  Resolves active standard `{project_id, agent_id}` for Router workspace
  knowledge. Returns `:none` when inactive, archived, non-standard, or missing
  in Salix, and `{:error, :unavailable}` on storage failure.
  """
  @spec resolve_workspace_knowledge_scope(String.t(), String.t(), String.t()) ::
          {:ok, %{project_id: String.t(), agent_id: String.t()}}
          | :none
          | {:error, :unavailable}
  def resolve_workspace_knowledge_scope(tenant_id, group_id, router_agent_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(router_agent_id) and router_agent_id != "" do
    query =
      from(o in Organization,
        join: p in Project,
        on: p.org_id == o.id,
        join: a in Agent,
        on: a.project_id == p.id,
        where:
          o.salix_tenant_id == ^tenant_id and
            o.status == "active" and
            p.salix_group_id == ^group_id and
            p.status == "active" and
            p.kind == "standard" and
            is_nil(p.archived_at) and
            a.salix_agent_id == ^router_agent_id and
            a.role == "router",
        select: %{project_id: p.id, agent_id: a.id},
        limit: 1
      )

    case Repo.one(query) do
      %{project_id: project_id, agent_id: agent_id} ->
        case verify_active_salix_router(router_agent_id, tenant_id, group_id) do
          :ok -> {:ok, %{project_id: project_id, agent_id: agent_id}}
          :none -> :none
          {:error, :unavailable} -> {:error, :unavailable}
        end

      nil ->
        :none
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  def resolve_workspace_knowledge_scope(_tenant_id, _group_id, _router_agent_id), do: :none

  @doc """
  Resolves standard CFT workspace knowledge writer scope `%{project_id, agent_id}`
  for a Group in `(tenant_id, group_id)` via its active configured Router agent
  in `ctl_group`. Used for sealed `preset_reflection` Loop workers so writes
  satisfy `triage_context_entries` foreign keys without touching `triage_product_runtime.ex`.
  Returns `:none` when not eligible and `{:error, :unavailable}` on storage failure.
  """
  @spec resolve_workspace_knowledge_group_writer_scope(String.t(), String.t()) ::
          {:ok, %{project_id: String.t(), agent_id: String.t()}}
          | :none
          | {:error, :unavailable}
  def resolve_workspace_knowledge_group_writer_scope(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case CasRecord.get(Keys.ctl_group(group_id)) do
      {:ok, %{"tenant_id" => ^tenant_id, "router_agent_id" => router_agent_id}}
      when is_binary(router_agent_id) ->
        case String.trim(router_agent_id) do
          "" -> :none
          trimmed -> resolve_workspace_knowledge_scope(tenant_id, group_id, trimmed)
        end

      {:ok, _other} ->
        :none

      {:error, :not_found} ->
        :none

      {:error, _reason} ->
        {:error, :unavailable}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  def resolve_workspace_knowledge_group_writer_scope(_tenant_id, _group_id), do: :none

  @doc """
  Resolves read-only standard CFT workspace knowledge scope `%{project_id}` for
  Workers in `(tenant_id, group_id)`. Reads the authoritative Salix Group
  record (`ctl_group`) to locate the active configured Router agent, then
  delegates to `resolve_workspace_knowledge_scope/3`. Returns `:none` when not
  eligible and `{:error, :unavailable}` on storage failure.
  """
  @spec resolve_workspace_knowledge_read_scope(String.t(), String.t()) ::
          {:ok, %{project_id: String.t()}} | :none | {:error, :unavailable}
  def resolve_workspace_knowledge_read_scope(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case resolve_workspace_knowledge_group_writer_scope(tenant_id, group_id) do
      {:ok, %{project_id: project_id}} -> {:ok, %{project_id: project_id}}
      :none -> :none
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  def resolve_workspace_knowledge_read_scope(_tenant_id, _group_id), do: :none

  defp verify_active_salix_router(router_agent_id, tenant_id, group_id) do
    case AgentPGStore.read_config(router_agent_id) do
      {:ok, %{record: %{"tenant_id" => ^tenant_id, "group_id" => ^group_id} = record}} ->
        if Map.has_key?(record, "archived_at"), do: :none, else: :ok

      {:ok, %{record: _mismatch}} ->
        :none

      {:error, :not_found} ->
        :none

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  @doc """
  Resolves the active product `project_id` for a Salix Group
  (`SalixIM.Ports.GroupTriageScope.resolve_project_id/2`). Returns `:none` when
  the organization or project is missing/inactive/archived, and
  `{:error, :unavailable}` on storage failure (fail-closed).
  """
  @spec resolve_project_id(String.t(), String.t()) ::
          {:ok, String.t()} | :none | {:error, :unavailable}
  def resolve_project_id(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    query =
      from(o in Organization,
        join: p in Project,
        on: p.org_id == o.id,
        where:
          o.salix_tenant_id == ^tenant_id and
            o.status == "active" and
            p.salix_group_id == ^group_id and
            p.status == "active" and
            is_nil(p.archived_at),
        select: p.id,
        limit: 1
      )

    case Repo.one(query) do
      project_id when is_binary(project_id) and project_id != "" -> {:ok, project_id}
      nil -> :none
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  def resolve_project_id(_tenant_id, _group_id), do: :none

  @doc """
  Provisioned router agents for a single project in `org`, without reading
  unrelated projects' rosters.
  """
  @spec router_agents_for_project(org_ref(), Project.t()) :: {:ok, [map()]} | {:error, term()}
  def router_agents_for_project(org, %Project{} = project) do
    with {:ok, %Organization{id: org_id}} <- fetch_org(org),
         true <- project.org_id == org_id || {:error, :project_not_found} do
      agents =
        if active_project?(project, org_id),
          do: project_router_agents(project),
          else: []

      {:ok, Enum.sort_by(agents, &{&1.project_name, &1.agent_name || "", &1.agent_id})}
    end
  end

  @doc """
  Fetches one active provisioned router agent in `org` (optionally scoped to
  `project`) without fanning out across the organization's project rosters.
  Enforces the exact same non-archived project and active router lifecycle
  bounds as `router_agents/1`.
  """
  @spec fetch_router_agent(org_ref(), String.t(), Project.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def fetch_router_agent(org, agent_ref, project \\ nil)

  def fetch_router_agent(org, agent_ref, %Project{} = project) when is_binary(agent_ref) do
    with {:ok, %Organization{id: org_id}} <- fetch_org(org),
         true <- active_project?(project, org_id) || {:error, :not_found},
         {:ok, %Agent{} = agent} <- Agents.get_project_agent(project.id, agent_ref),
         true <- active_router_agent?(agent) || {:error, :not_found} do
      {:ok, router_agent_row(agent, project)}
    end
  end

  def fetch_router_agent(org, agent_ref, nil) when is_binary(agent_ref) do
    with {:ok, %Organization{id: org_id}} <- fetch_org(org),
         {:ok, %Agent{} = agent} <- Agents.get_agent(agent_ref),
         %Project{} = project <-
           BridgeForTeams.Repo.get_by(Project, id: agent.project_id, org_id: org_id) ||
             {:error, :not_found},
         true <- active_project?(project, org_id) || {:error, :not_found},
         true <- active_router_agent?(agent) || {:error, :not_found} do
      {:ok, router_agent_row(agent, project)}
    end
  end

  def fetch_router_agent(_org, _agent_ref, _project), do: {:error, :not_found}

  @doc """
  The org's group router agents.
  """
  @spec router_agents(org_ref()) :: {:ok, [map()]} | {:error, term()}
  def router_agents(org) do
    with {:ok, %Organization{} = org} <- fetch_org(org) do
      agents =
        org.id
        |> Projects.list_projects()
        |> Enum.filter(&present?(&1.salix_group_id))
        |> SystemsClock.async_stream(&project_router_agents/1,
          max_concurrency: @scope_max_concurrency,
          timeout: :infinity
        )
        |> Enum.flat_map(fn {:ok, rows} -> rows end)
        |> Enum.sort_by(&{&1.project_name, &1.agent_name || "", &1.agent_id})

      {:ok, agents}
    end
  end

  defp active_project?(
         %Project{org_id: proj_org_id, archived_at: nil, salix_group_id: group_id, kind: kind},
         org_id
       ),
       do: proj_org_id == org_id and present?(group_id) and kind == "standard"

  defp active_project?(_project, _org_id), do: false

  defp active_router_agent?(%Agent{
         role: "router",
         salix_agent_id: salix_id,
         provisioning: nil,
         salix: %{} = salix
       }),
       do: present?(salix_id) and is_nil(salix["archived_at"])

  defp active_router_agent?(_agent), do: false

  defp project_router_agents(%Project{} = project) do
    project.id
    |> Agents.list_agents()
    |> Enum.filter(&(&1.role == "router" and present?(&1.salix_agent_id)))
    |> Enum.map(&router_agent_row(&1, project))
  end

  defp router_agent_row(%Agent{} = agent, %Project{} = project),
    do: %{
      agent_id: agent.id,
      salix_agent_id: agent.salix_agent_id,
      agent_name: agent.salix["name"],
      group_id: project.salix_group_id,
      project_id: project.id,
      project_name: project.name
    }

  defp fetch_org(%Organization{} = org), do: {:ok, org}
  defp fetch_org(org_id) when is_binary(org_id), do: Orgs.get_org(org_id)
  defp fetch_org(_org), do: {:error, :not_found}

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
