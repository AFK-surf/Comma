defmodule BridgeForTeamsWeb.DashboardProjects do
  @moduledoc """
  Builds the Agent Swarms page payload and manages organization departments and
  Agent Swarm creation for `DashboardAPIController`.

  The list holds the Agent Swarms the caller can see (all of them for owners
  and admins, the granted ones for members), one page of 50 grouped by
  department (departments by name, then Swarms without one), filtered in the
  same query. `department_counts` and `unassigned_count` count every matching
  Swarm of each group, also those on later pages. Organization owners and admins also receive the full
  department and active-Swarm catalog so they can group Swarms into departments
  and configure cross-Swarm conversation search grants. While strict Swarm
  governance is on, only owners manage departments
  (`SwarmGovernance.org_derived_admin?/2`): an admin's department write is
  refused with 403 and audited as denied, and an admin's page is a member's.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.{Departments, Observability, Projects, SwarmGovernance}
  alias BridgeForTeamsWeb.Dashboard.CoreComponents

  @doc "One page of Agent Swarms, department rows, and viewer capabilities."
  def page(org, user, params, org_role \\ "member") do
    can_manage = SwarmGovernance.org_derived_admin?(org, org_role)

    page =
      Projects.page_projects_for_user(org.id, user.id,
        query: params["query"],
        after: params["cursor"]
      )

    departments = Departments.list_departments(org.id)
    dept_by_id = Map.new(departments, &{&1.id, &1})

    counts = %{
      "department_counts" => page.department_counts,
      "unassigned_count" => page.unassigned_count
    }

    if can_manage do
      catalog = Departments.list_org_project_catalog(org.id)
      proj_by_id = Map.new(catalog, &{&1.id, &1})
      grants = Departments.list_search_grants(org.id)
      grants_by_subj = Enum.group_by(grants, &{&1.subject_kind, &1.subject_id})

      %{
        "viewer" => viewer(org, user, org_role, true),
        "departments" =>
          Enum.map(departments, fn dept ->
            targets =
              grants_by_subj
              |> Map.get({"department", dept.id}, [])
              |> serialize_targets("department", dept.id, dept_by_id, proj_by_id)

            %{
              "id" => dept.id,
              "name" => dept.name,
              "targets" => targets
            }
          end),
        "catalog_swarms" =>
          Enum.map(catalog, fn proj ->
            %{
              "id" => proj.id,
              "name" => proj.name,
              "department_id" => proj.department_id
            }
          end),
        "projects" =>
          Enum.map(page.entries, fn project ->
            extra =
              grants_by_subj
              |> Map.get({"project", project.id}, [])
              |> serialize_targets("project", project.id, dept_by_id, proj_by_id)

            public_project(project, dept_by_id, extra)
          end),
        "next_cursor" => page.next_cursor
      }
      |> Map.merge(counts)
    else
      # Only departments that hold a Swarm this member sees (on any page).
      visible_dept_ids = page.department_counts |> Map.keys() |> MapSet.new()

      %{
        "viewer" => viewer(org, user, org_role, false),
        "departments" =>
          departments
          |> Enum.filter(&MapSet.member?(visible_dept_ids, &1.id))
          |> Enum.map(&%{"id" => &1.id, "name" => &1.name, "targets" => []}),
        "catalog_swarms" => [],
        "projects" => Enum.map(page.entries, &public_project(&1, dept_by_id, [])),
        "next_cursor" => page.next_cursor
      }
      |> Map.merge(counts)
    end
  end

  # What the caller may do on the page. `can_request`: strict Swarm governance
  # is on and the caller is no owner, so they ask for a Swarm
  # (`DashboardProjectCreationRequests`). `existing_restricted_kinds` (owners
  # only): the `"cxo"` and `"privacy"` kinds the organization already holds,
  # at most one active Project each.
  defp viewer(org, user, org_role, can_manage) do
    strict = SwarmGovernance.strict?(org.id)

    viewer = %{
      "can_create" => Projects.can_create_project?(org.id, user.id),
      "can_manage_departments" => can_manage,
      "strict_swarm_governance" => strict,
      "can_request" => strict and org_role != "owner"
    }

    if org_role == "owner" do
      Map.put(viewer, "existing_restricted_kinds", Projects.restricted_kinds_in_use(org.id))
    else
      viewer
    end
  end

  @doc """
  Create an Agent Swarm from `name`, `slug`, optional `department_id` and
  optional `kind` (`"standard"` when absent; `"cxo"` and `"privacy"` for an
  org owner only, without a department, one active each per organization).
  """
  def create(org, user, params) do
    attrs = Map.take(params, ~w(name slug department_id))

    with {:ok, kind} <- project_kind(params["kind"]),
         true <- Projects.can_create_project?(org.id, user.id) || :cannot_create do
      case Projects.create_project(org.id, attrs,
             creator_user_id: user.id,
             actor_label: actor_label(user),
             kind: kind
           ) do
        {:ok, project} ->
          dept_by_id =
            org.id
            |> Departments.list_departments()
            |> Map.new(&{&1.id, &1})

          {:ok, public_project(project, dept_by_id, [])}

        {:error, %Ecto.Changeset{} = changeset} ->
          invalid_project(changeset)

        {:error, :department_forbidden} ->
          {:error, 403, "forbidden",
           gettext("Only organization owners and admins can assign a department."), %{}}

        {:error, :invalid_department} ->
          {:error, 422, "invalid_department", gettext("Choose an existing department."),
           %{"fields" => %{"department_id" => [gettext("is invalid")]}}}

        {:error, :effective_target_limit_exceeded} ->
          effective_target_limit_error()

        {:error, :project_quota_reached} ->
          quota_reached()

        {:error, :swarm_creation_approval_required} ->
          approval_required()

        {:error, :restricted_project_forbidden} ->
          {:error, 403, "forbidden",
           gettext("Only organization owners can create this type of Agent Swarm."), %{}}

        {:error, :restricted_project_department} ->
          {:error, 422, "invalid_department",
           gettext("This type of Agent Swarm cannot belong to a department."),
           %{"fields" => %{"department_id" => [gettext("is invalid")]}}}

        {:error, _reason} ->
          {:error, 500, "write_failed",
           gettext("Could not create the Agent Swarm. Please try again."), %{}}
      end
    else
      :invalid_kind ->
        {:error, 422, "invalid_kind", gettext("Choose an Agent Swarm type."),
         %{"fields" => %{"kind" => [gettext("is invalid")]}}}

      :cannot_create ->
        denied_create(org, user, attrs)
    end
  end

  # The only `kind` error a valid kind can meet: the organization already holds
  # an active Project of that restricted kind.
  defp invalid_project(%Ecto.Changeset{errors: errors} = changeset) do
    if Keyword.has_key?(errors, :kind) do
      {:error, 409, "swarm_kind_taken",
       gettext("This organization already has an Agent Swarm of this type."), %{}}
    else
      {:error, 422, "invalid_project", gettext("Couldn't create the Agent Swarm."),
       %{
         "fields" => Ecto.Changeset.traverse_errors(changeset, &CoreComponents.translate_error/1)
       }}
    end
  end

  defp project_kind(kind) when kind in [nil, ""], do: {:ok, "standard"}

  defp project_kind(kind) do
    if kind in BridgeForTeams.Schema.Project.kinds(), do: {:ok, kind}, else: :invalid_kind
  end

  defp denied_create(org, user, attrs) do
    # Under strict Swarm governance someone who is not an owner asks for a
    # Swarm (`BridgeForTeams.ProjectCreationRequests`).
    reason =
      if SwarmGovernance.strict?(org.id),
        do: :swarm_creation_approval_required,
        else: :project_quota_reached

    _ =
      Projects.record_project_write_attempt(
        {:org, org.id},
        "project.created",
        "denied",
        reason,
        [actor_user_id: user.id, actor_label: actor_label(user)],
        metadata: %{
          "attempted_name_configured" => present?(attrs["name"]),
          "attempted_slug_configured" => present?(attrs["slug"]),
          "surface" => "project_index"
        }
      )

    if reason == :swarm_creation_approval_required,
      do: approval_required(),
      else: quota_reached()
  end

  defp approval_required,
    do:
      {:error, 403, "swarm_creation_approval_required",
       gettext("Ask an organization owner to approve a new Agent Swarm."), %{}}

  @doc """
  Create a department (with optional initial `targets`) and answer the refreshed
  page, filtered by the caller's `query`.
  """
  def create_department(org, user, org_role, params) do
    attrs = Map.take(params, ~w(name targets))

    with :ok <- manage_departments(org, user, org_role, "department.created", nil) do
      case Departments.create_department(org.id, attrs, audit_opts(user)) do
        {:ok, _dept} ->
          {:ok, refreshed_page(org, user, org_role, params)}

        {:error, %Ecto.Changeset{} = changeset} ->
          department_changeset_error(changeset, gettext("Could not create the department."))

        {:error, :invalid_targets} ->
          invalid_targets_error()

        {:error, :department_limit_reached} ->
          {:error, 422, "department_limit_reached",
           gettext("An organization can have at most %{count} departments.",
             count: Departments.max_departments()
           ), %{}}

        {:error, :effective_target_limit_exceeded} ->
          effective_target_limit_error()

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Could not create the department."), %{}}
      end
    end
  end

  @doc "Update a department's name and/or `targets`, answering the refreshed page."
  def update_department(org, user, org_role, department_id, params) do
    attrs = Map.take(params, ~w(name targets))

    with :ok <- manage_departments(org, user, org_role, "department.updated", department_id) do
      case Departments.update_department(org.id, department_id, attrs, audit_opts(user)) do
        {:ok, _dept} ->
          {:ok, refreshed_page(org, user, org_role, params)}

        {:error, :effective_target_limit_exceeded} ->
          effective_target_limit_error()

        {:error, :not_found} ->
          department_not_found()

        {:error, %Ecto.Changeset{} = changeset} ->
          department_changeset_error(changeset, gettext("Could not update the department."))

        {:error, :invalid_targets} ->
          invalid_targets_error()

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Could not update the department."), %{}}
      end
    end
  end

  @doc "Delete a department (unassigning its Swarms) and answer the refreshed page."
  def delete_department(org, user, org_role, department_id, params \\ %{}) do
    with :ok <- manage_departments(org, user, org_role, "department.deleted", department_id) do
      case Departments.delete_department(org.id, department_id, audit_opts(user)) do
        :ok ->
          {:ok, refreshed_page(org, user, org_role, params)}

        {:error, :not_found} ->
          department_not_found()

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Could not delete the department."), %{}}
      end
    end
  end

  # Organization owners, and admins while strict Swarm governance is off. A
  # refused write is audited as denied (`department_id` is the caller's input,
  # recorded only when it is a UUID).
  defp manage_departments(org, user, org_role, action, department_id) do
    if SwarmGovernance.org_derived_admin?(org, org_role) do
      :ok
    else
      resource_id =
        case department_id && Ecto.UUID.cast(department_id) do
          {:ok, id} -> id
          _ -> nil
        end

      _ =
        Observability.record_write_attempt(%{
          org_id: org.id,
          actor_user_id: user.id,
          actor_label: actor_label(user),
          action: action,
          resource_type: "department",
          resource_id: resource_id,
          result: "denied",
          reason: :forbidden,
          request_id: SystemsRuntime.Proc.uuid(),
          surface: "project_index",
          metadata: %{}
        })

      {:error, 403, "forbidden", gettext("Only organization owners can manage departments."), %{}}
    end
  end

  @doc false
  def serialize_targets(grants, subject_kind, subject_id, dept_by_id, proj_by_id) do
    grants
    |> Enum.flat_map(fn grant ->
      cond do
        grant.target_kind == "all_departments" ->
          [%{"kind" => "all_departments", "id" => grant.org_id, "name" => "All departments"}]

        subject_kind == "department" and grant.target_kind == "department" and
            grant.target_id == subject_id ->
          case Map.get(dept_by_id, grant.target_id) do
            %{name: name} -> [%{"kind" => "self", "id" => subject_id, "name" => name}]
            nil -> []
          end

        grant.target_kind == "department" ->
          case Map.get(dept_by_id, grant.target_id) do
            %{id: id, name: name} -> [%{"kind" => "department", "id" => id, "name" => name}]
            nil -> []
          end

        grant.target_kind == "project" ->
          case Map.get(proj_by_id, grant.target_id) do
            %{id: id, name: name} -> [%{"kind" => "project", "id" => id, "name" => name}]
            nil -> []
          end

        true ->
          []
      end
    end)
    |> Enum.sort_by(fn
      %{"kind" => "all_departments"} -> 0
      %{"kind" => "self"} -> 1
      %{"kind" => "department"} -> 2
      %{"kind" => "project"} -> 3
      _ -> 4
    end)
  end

  defp department_changeset_error(changeset, message) do
    {:error, 422, "invalid_department", message,
     %{
       "fields" => Ecto.Changeset.traverse_errors(changeset, &CoreComponents.translate_error/1)
     }}
  end

  # The first page again after a department write, keeping the caller's filter.
  defp refreshed_page(org, user, org_role, params),
    do: page(org, user, Map.take(params, ~w(query)), org_role)

  @doc false
  def effective_target_limit_error,
    do:
      {:error, 422, "effective_target_limit_exceeded",
       gettext(
         "An Agent Swarm can search at most %{count} other Agent Swarms. Remove some departments or Agent Swarms and try again.",
         count: Departments.max_effective_targets()
       ), %{}}

  defp department_not_found,
    do: {:error, 404, "department_not_found", gettext("Department not found."), %{}}

  defp invalid_targets_error,
    do:
      {:error, 422, "invalid_targets",
       gettext("Choose existing departments or Agent Swarms in this organization."), %{}}

  # Every caller here is an org member, so the only refusal is an ordinary
  # member whose one Agent Swarm already exists.
  defp quota_reached,
    do:
      {:error, 403, "project_quota_reached",
       gettext("Org members can create only one Agent Swarm; you have already created yours."),
       %{}}

  defp public_project(project, dept_by_id, extra_targets) do
    dept_name =
      case project.department_id && Map.get(dept_by_id, project.department_id) do
        %{name: name} -> name
        _ -> nil
      end

    %{
      "id" => project.id,
      "name" => project.name,
      "slug" => project.slug,
      "salix_group_id" => project.salix_group_id,
      "status" => project.status,
      "created_at" => project.created_at,
      "department_id" => project.department_id,
      "department_name" => dept_name,
      "kind" => project.kind,
      "extra_targets" => extra_targets
    }
  end

  defp audit_opts(user),
    do: [
      actor_user_id: user.id,
      actor_label: actor_label(user),
      request_id: SystemsRuntime.Proc.uuid()
    ]

  defp actor_label(user) do
    cond do
      present?(user.email) -> String.trim(user.email)
      present?(user.name) -> String.trim(user.name)
      true -> user.id
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
