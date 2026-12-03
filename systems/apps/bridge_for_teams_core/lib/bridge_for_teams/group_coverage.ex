defmodule BridgeForTeams.GroupCoverage do
  @moduledoc """
  Applies CFT Swarm access before reading Salix coverage. A `"cxo"` Swarm is
  covered only for an org owner; a `"privacy"` Swarm's chats are covered for
  nobody (`Memberships.conversable_kinds/1`).
  """

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Observability, Projects, Repo, TaskSupervisor}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{AuditLog, Project, ProjectMembership}

  @admin_roles ~w(owner admin)
  @project_limit 1_000
  @cooldown 60
  @refresh_action "group_coverage.refresh_requested"
  @read_timeout 1_000
  @providers ~w(slack feishu lark qq telegram wecom signal)
  @boundaries ~w(internal external unknown)

  def details_allowed?(org, user, role),
    do:
      governed(org, role) in @admin_roles or Repo.exists?(project_query(org.id, user.id, "admin"))

  def org_summary(org, user, role) do
    role = governed(org, role)
    scope = scope(role)

    optional_read(fn ->
      with {:ok, projects} <- projects(org, user, role, :visible) do
        summary(org, projects, scope)
      end
    end)
  end

  def project_summary(_org, %{kind: "privacy"}), do: nil

  def project_summary(org, %{archived_at: nil} = project) do
    optional_read(fn -> summary(org, [project], "accessible_swarms") end)
  end

  def project_summary(_org, _project), do: nil

  def connections(_org, %{kind: "privacy"}), do: nil

  def connections(org, %{archived_at: nil, salix_group_id: group}) when is_binary(group) do
    optional_read(fn ->
      Client.call_optional(:group_coverage, [org.salix_tenant_id, :connections, [group]])
    end)
  end

  def connections(_org, _project), do: nil

  def chats(org, user, role, params) do
    role = governed(org, role)

    with {:ok, projects} <- projects(org, user, role, :administered),
         true <- role in @admin_roles or projects != [],
         {:ok, filters} <- filters(projects, params),
         {:ok, result} <- read(org.salix_tenant_id, :chats, [groups(projects), filters]) do
      by_group = Map.new(projects, &{&1.salix_group_id, public_project(&1)})

      items =
        Enum.map(result.items, fn chat ->
          swarms =
            chat.group_ids |> Enum.map(&Map.fetch!(by_group, &1)) |> Enum.sort_by(& &1.name)

          chat
          |> Map.take([:name, :provider, :boundary, :overlap_count])
          |> Map.put(:projects, swarms)
        end)

      {:ok,
       %{
         items: items,
         next_cursor: result.next_cursor,
         previous_cursor: result.previous_cursor,
         projects: Enum.map(projects, &public_project/1),
         summary: Map.put(result.summary, :scope, scope(role))
       }}
    else
      false ->
        {:error, :forbidden}

      {:error, _} = error ->
        error
    end
  end

  def refresh(org, user, role, request_id),
    do: do_refresh(org, user, governed(org, role), request_id)

  # Under strict Swarm governance (`BridgeForTeams.SwarmGovernance`) an org
  # admin who is not an owner sees and refreshes only the Swarms they hold a
  # grant on, as a member does.
  defp governed(org, "admin"),
    do: if(BridgeForTeams.SwarmGovernance.strict?(org.id), do: "member", else: "admin")

  defp governed(_org, role), do: role

  defp do_refresh(org, user, role, request_id) when role in @admin_roles do
    with {:ok, projects} <- projects(org, user, role, :administered) do
      case Repo.transaction(
             fn ->
               lock_refresh(org.id)
               result = request_refresh(org.salix_tenant_id, groups(projects))

               case Observability.record_audit(%{
                      org_id: org.id,
                      actor_type: "user",
                      actor_user_id: user.id,
                      action: @refresh_action,
                      resource_type: "organization",
                      resource_id: org.id,
                      result: if(match?({:ok, _}, result), do: "ok", else: "failed"),
                      request_id: request_id
                    }) do
                 {:ok, _audit} -> result
                 {:error, _} -> Repo.rollback(:audit_unavailable)
               end
             end,
             timeout: 25_000
           ) do
        {:ok, result} -> result
        {:error, _} = error -> error
      end
    end
  end

  defp do_refresh(_org, _user, _role, _request_id), do: {:error, :forbidden}

  defp lock_refresh(org_id) do
    key = @refresh_action <> ":" <> org_id
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])
    now = SystemsClock.utc_now()
    cutoff = DateTime.add(now, -@cooldown, :second)

    last =
      Repo.one(
        from(a in AuditLog,
          where:
            a.org_id == ^org_id and a.action == @refresh_action and a.result == "ok" and
              a.created_at > ^cutoff,
          order_by: [desc: a.created_at],
          limit: 1,
          select: a.created_at
        )
      )

    if last do
      seconds = @cooldown - DateTime.diff(now, last, :second)
      Repo.rollback({:cooldown, min(@cooldown, seconds)})
    end
  end

  defp request_refresh(tenant, groups) do
    case Client.call_optional(:group_coverage, [tenant, :refresh, [groups]]) do
      {:ok, %{queued: 0, failed: failed}} when failed > 0 -> {:error, :refresh_unavailable}
      {:ok, result} -> {:ok, Map.put(result, :retry_after_seconds, @cooldown)}
      {:error, _} -> {:error, :refresh_unavailable}
    end
  end

  defp projects(org, _user, role, _) when role in @admin_roles,
    do:
      bounded(
        Projects.list_projects(org.id,
          limit: @project_limit + 1,
          kinds: Memberships.conversable_kinds(role)
        )
      )

  defp projects(org, user, _role, access) do
    required_role = if access == :administered, do: "admin"

    projects =
      org.id
      |> project_query(user.id, required_role)
      |> limit(^(@project_limit + 1))
      |> Repo.all()

    bounded(projects)
  end

  defp project_query(org_id, user_id, required_role) do
    query =
      from(p in Project,
        join: m in ProjectMembership,
        on: m.project_id == p.id,
        where:
          p.org_id == ^org_id and m.user_id == ^user_id and is_nil(p.archived_at) and
            p.kind == "standard",
        order_by: [asc: p.name, asc: p.id]
      )

    if required_role, do: where(query, [_p, m], m.role == ^required_role), else: query
  end

  defp bounded(projects) when length(projects) <= @project_limit, do: {:ok, projects}
  defp bounded(_projects), do: {:error, :budget_exceeded}

  defp summary(org, projects, scope) do
    with {:ok, result} <-
           Client.call_optional(:group_coverage, [
             org.salix_tenant_id,
             :summary,
             [groups(projects)]
           ]) do
      {:ok, Map.put(result, :scope, scope)}
    end
  end

  defp filters(projects, params) do
    project_id = blank_to_nil(params["project"])
    provider = blank_to_nil(params["provider"])
    boundary = blank_to_nil(params["boundary"])

    with {:ok, group_id} <- selected_group(projects, project_id),
         true <- is_nil(provider) or provider in @providers,
         true <- is_nil(boundary) or boundary in @boundaries,
         {:ok, offset} <- offset(blank_to_nil(params["cursor"])) do
      {:ok, %{group_id: group_id, provider: provider, boundary: boundary, offset: offset}}
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :invalid_filter}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp selected_group(_projects, nil), do: {:ok, nil}

  defp selected_group(projects, id) do
    case Enum.find(projects, &(&1.id == id)) do
      nil -> {:error, :forbidden}
      project -> {:ok, project.salix_group_id || ""}
    end
  end

  defp offset(nil), do: {:ok, 0}

  defp offset(cursor) when is_binary(cursor) and byte_size(cursor) <= 5 do
    case Integer.parse(cursor) do
      {offset, ""} when offset in 0..20_000 -> {:ok, offset}
      _ -> :error
    end
  end

  defp offset(_cursor), do: :error

  defp scope(role) when role in @admin_roles, do: "org"
  defp scope(_role), do: "accessible_swarms"

  defp groups(projects),
    do: projects |> Enum.map(& &1.salix_group_id) |> Enum.filter(&is_binary/1)

  defp public_project(project), do: %{id: project.id, name: project.name}

  defp read(tenant, operation, args) do
    case optional_read(fn -> Client.call_optional(:group_coverage, [tenant, operation, args]) end) do
      nil -> {:error, :unavailable}
      result -> {:ok, result}
    end
  end

  defp optional_read(read) do
    task = SystemsRuntime.TaskSupervisor.async_nolink(TaskSupervisor, read)

    case SystemsRuntime.Task.yield(task, SystemsClock.timeout(@read_timeout)) ||
           SystemsRuntime.Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, result}} -> result
      _ -> nil
    end
  end
end
