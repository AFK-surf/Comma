defmodule BridgeForTeams.Projects do
  @moduledoc """
  Project context (design §6.1). Creating a project assigns
  a canonical Salix group id (within its
  org's tenant), creates the default router subagent, and enqueues reconcile
  rows in the same Ecto transaction as the row inserts (transactional outbox).
  """
  import Ecto.Query

  alias BridgeForTeams.{Departments, Memberships, Models, Observability, Repo}
  alias BridgeForTeams.Outbox
  alias BridgeForTeams.Salix.{Client, Identity}

  alias BridgeForTeams.Schema.{
    Agent,
    Department,
    OrgMembership,
    Organization,
    Project,
    ProjectMembership
  }

  alias SalixStore.Ids

  # How many non-archived Agent Swarms an ordinary org member may create per org.
  @member_project_quota 1
  # The Agent Swarms list loads this many rows per page.
  @project_page_limit 50

  @doc """
  Create a project under an org. Assigns the Salix group id, creates the first
  router subagent, and enqueues reconcile (create group in the org's tenant,
  create the agent, then set the group router). Runs in a transaction with the
  outbox writes.

  When `creator_user_id` belongs to an ordinary org member, at most
  #{@member_project_quota} non-archived project(s) created by them may exist in
  the org — beyond that this returns `{:error, :project_quota_reached}`.
  Owners/admins (and callers without a creator, e.g. seeds) are unlimited.

  `opts[:kind]` sets the Project's immutable `kind` (`Project.kinds/0`,
  `"standard"` when absent); `attrs` cannot set it. A `"cxo"` or `"privacy"`
  Project takes no department (`:restricted_project_department`), and its
  creator, when given, must be an org owner (`:restricted_project_forbidden`).
  A `"privacy"` Project's creator gets no grant on it.

  While the Organization's strict Swarm governance is on
  (`BridgeForTeams.SwarmGovernance`), a creator who is not an org `owner`
  under the organization row lock creates no Project of any kind:
  `{:error, :swarm_creation_approval_required}`, audited as denied. They ask
  for one instead (`BridgeForTeams.ProjectCreationRequests`). Calls without a
  creator (seeds, system paths) are not affected.

  An approved creation request creates its Swarm through
  `create_approved_project/4`, never through this function: an
  `opts[:approved_by]` given here is dropped.

  No Project is created as an AI colleague: an `:operator` option is ignored.
  Two more options: `:router_system_prompt` (the default Router's initial
  instructions) and
  `:after_create`, a function of the new Project and its Router that runs in
  the same transaction after the create rows are enqueued and answers `:ok`
  or `{:error, reason}` (which rolls the whole create back).
  """
  @spec create_project(Ecto.UUID.t(), map(), keyword()) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t() | term()}
  def create_project(org_id, attrs, opts \\ []) do
    opts = Keyword.delete(opts, :approved_by)
    creator_user_id = Keyword.get(opts, :creator_user_id)
    opts = put_actor_from_creator(opts, creator_user_id)
    org = Repo.get(Organization, org_id)

    attrs =
      attrs
      |> normalize()
      |> ensure_slug()
      |> Map.put("kind", Keyword.get(opts, :kind, "standard"))

    result =
      case org do
        %Organization{} ->
          Identity.retry_generated(
            fn -> create_project_once(org_id, attrs, org, creator_user_id, opts) end,
            [:salix_group_id, :salix_agent_id]
          )

        nil ->
          {:error, :org_not_found}
      end

    maybe_record_project_create_failure(result, org_id, attrs, opts)
  end

  defp create_project_once(org_id, attrs, org, creator_user_id, opts) do
    raw_dept = attrs["department_id"]

    Repo.transaction(fn ->
      Departments.lock_organization!(org_id)
      before_search = Departments.effective_search_group_ids_by_project(org_id)

      with :ok <- check_strict_direct_create(org, creator_user_id, opts),
           :ok <- check_member_quota(org_id, creator_user_id, opts),
           :ok <- check_restricted_create(org_id, attrs, creator_user_id),
           {:ok, dept_id} <-
             authorize_and_resolve_create_department(org_id, creator_user_id, raw_dept),
           %Organization{} = org <- org,
           merged_attrs =
             attrs
             |> Map.merge(%{
               "org_id" => org_id,
               "salix_group_id" => project_group_id(org)
             })
             |> Map.delete("department_id")
             |> maybe_put("created_by_user_id", creator_user_id),
           {:ok, project} <-
             %Project{}
             |> Project.changeset(merged_attrs)
             |> Project.put_department(dept_id)
             |> Repo.insert(),
           :ok <- Departments.check_effective_target_limit(org_id),
           {:ok, router} <-
             insert_default_router(project, org, Keyword.get(opts, :router_system_prompt)),
           {:ok, _acl} <- maybe_insert_creator_acl(project, creator_user_id) do
        {initial_search_group_ids, :ok} =
          Departments.reconcile_after_project_created(org, project, before_search)

        enqueue_create(project, org, router, initial_search_group_ids, opts)

        # After the Group's create row, so it runs once the Group exists.
        with :ok <- record_non_team_group_marker(org.salix_tenant_id, project),
             :ok <- enqueue_cxo_global_read(project),
             :ok <- run_after_create(opts, project, router),
             {:ok, _audit} <- maybe_record_project_audit("project.created", project, opts) do
          project
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      else
        nil -> Repo.rollback(:org_not_found)
        {:error, cs} -> Repo.rollback(cs)
      end
    end)
  end

  @doc """
  Create the `"standard"` Project of an approved creation request
  (`BridgeForTeams.ProjectCreationRequests.approve/4`), with `lead_user_id`
  as its creator and only explicit lead. Call it inside the approval's
  transaction, after it locked the organization, the approver's and the
  lead's memberships and the request. `opts` must carry `:approved_by` (the
  owner) and `:slug_suffix` (from the request id, so that two Swarms of the
  same name get distinct slugs). The creator then needs no owner role and no
  member quota, and the Group is made with its inbound whitelist and memory
  writes locked. On `{:error, _}` the transaction is rolled back: the caller
  rolls back at once and runs no further query.
  """
  @spec create_approved_project(Ecto.UUID.t(), String.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t() | term()}
  def create_approved_project(org_id, name, lead_user_id, opts) do
    true = is_binary(Keyword.fetch!(opts, :approved_by))
    suffix = Keyword.fetch!(opts, :slug_suffix)

    slug =
      case slugify(name) do
        "" -> "swarm-" <> suffix
        base -> base <> "-" <> suffix
      end

    attrs = %{"name" => name, "slug" => slug, "kind" => "standard"}
    org = Repo.get(Organization, org_id)
    create_project_once(org_id, attrs, org, lead_user_id, opts)
  end

  defp run_after_create(opts, project, router) do
    case Keyword.get(opts, :after_create) do
      nil -> :ok
      fun when is_function(fun, 2) -> fun.(project, router)
    end
  end

  # Under strict Swarm governance only a current org owner creates a Project
  # directly; anyone else asks for one. Runs under the organization row lock,
  # which turning the switch on or off also takes.
  defp check_strict_direct_create(_org, nil, _opts), do: :ok

  defp check_strict_direct_create(%Organization{} = org, creator_user_id, opts) do
    cond do
      Keyword.get(opts, :approved_by) != nil -> :ok
      not BridgeForTeams.SwarmGovernance.strict?(org.id) -> :ok
      match?({:ok, "owner"}, Memberships.org_role(org.id, creator_user_id)) -> :ok
      true -> {:error, :swarm_creation_approval_required}
    end
  end

  defp check_strict_direct_create(nil, _creator_user_id, _opts), do: :ok

  # Only the org owner creates a restricted Project, and never in a department.
  defp check_restricted_create(org_id, %{"kind" => kind} = attrs, creator_user_id)
       when kind in ["cxo", "privacy"] do
    cond do
      attrs["department_id"] not in [nil, ""] ->
        {:error, :restricted_project_department}

      is_nil(creator_user_id) ->
        :ok

      match?({:ok, "owner"}, Memberships.org_role(org_id, creator_user_id)) ->
        :ok

      true ->
        {:error, :restricted_project_forbidden}
    end
  end

  defp check_restricted_create(_org_id, _attrs, _creator_user_id), do: :ok

  defp authorize_and_resolve_create_department(_org_id, _creator_user_id, dept)
       when dept in [nil, ""],
       do: {:ok, nil}

  defp authorize_and_resolve_create_department(org_id, nil, dept),
    do: Departments.resolve_department_id(org_id, dept)

  defp authorize_and_resolve_create_department(org_id, creator_user_id, dept) do
    if Departments.org_admin?(org_id, creator_user_id) do
      Departments.resolve_department_id(org_id, dept)
    else
      {:error, :department_forbidden}
    end
  end

  defp project_group_id(%Organization{salix_tenant_id: tenant_id}),
    do: Ids.new_group_id(tenant_id)

  @doc "Fetch a project by id."
  @spec get_project(Ecto.UUID.t()) :: {:ok, Project.t()} | {:error, :not_found}
  def get_project(id) do
    case Repo.get(Project, id) do
      nil -> {:error, :not_found}
      project -> {:ok, project}
    end
  end

  @doc "Fetch a project by its canonical Salix group id."
  @spec get_project_by_salix_group(String.t()) :: {:ok, Project.t()} | {:error, :not_found}
  def get_project_by_salix_group(group_id) do
    case Repo.get_by(Project, salix_group_id: group_id) do
      nil -> {:error, :not_found}
      project -> {:ok, project}
    end
  end

  @doc """
  List projects in an org (excludes archived), by name. `:limit` caps the
  rows. `:kinds` picks the Project kinds: `["standard"]` when absent, so an
  org-wide list never shows a `"cxo"` or `"privacy"` Project unless the
  caller asks for it (`Memberships.visible_kinds/1` for an org role, or
  `:all` for system work that is not shown to a person).
  """
  @spec list_projects(Ecto.UUID.t(), keyword()) :: [Project.t()]
  def list_projects(org_id, opts \\ []) do
    kinds =
      case Keyword.get(opts, :kinds, ["standard"]) do
        :all -> Project.kinds()
        kinds when is_list(kinds) -> kinds
      end

    query =
      from(p in Project,
        where: p.org_id == ^org_id and is_nil(p.archived_at) and p.kind in ^kinds,
        order_by: [asc: p.name, asc: p.id]
      )

    case Keyword.get(opts, :limit) do
      limit when is_integer(limit) and limit > 0 -> query |> limit(^limit) |> Repo.all()
      _ -> Repo.all(query)
    end
  end

  @doc """
  List projects in an org visible to a user (`Memberships.visible_projects_query/2`):
  org owners/admins see every `"standard"` Agent Swarm, ordinary org members
  only those with explicit ACL grants, and only an org owner sees the
  `"cxo"` and `"privacy"` ones.
  """
  @spec list_projects_for_user(Ecto.UUID.t(), Ecto.UUID.t()) :: [Project.t()]
  def list_projects_for_user(org_id, user_id) do
    org_id
    |> Memberships.visible_projects_query(user_id)
    |> order_by([project: p], asc: p.name, asc: p.id)
    |> Repo.all()
  end

  @doc """
  One page of the projects in an org visible to a user (the rows of
  `list_projects_for_user/2`) in one query, grouped by department: departments
  by name (case-insensitive), then Projects without a department, each group by
  Project name. A later page only appends to the last group of the page before
  it. Options: `:query` matches a case-insensitive substring of the name, slug,
  Salix group id or department name; `:after` takes a previous page's
  `next_cursor`; `:limit` is at most #{@project_page_limit}. An unreadable
  cursor starts from the first page.

  `department_counts` (by department id) and `unassigned_count` count every
  Project that matches the same visibility and query, not only this page's.
  """
  @spec page_projects_for_user(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) :: %{
          entries: [Project.t()],
          next_cursor: String.t() | nil,
          department_counts: %{Ecto.UUID.t() => non_neg_integer()},
          unassigned_count: non_neg_integer()
        }
  def page_projects_for_user(org_id, user_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @project_page_limit) |> min(@project_page_limit) |> max(1)
    visible = visible_projects_query(org_id, user_id, opts[:query])

    rows =
      visible
      |> join(:left, [project: p], d in Department, as: :department, on: d.id == p.department_id)
      |> order_by([project: p, department: d],
        asc: fragment("CASE WHEN ? IS NULL THEN 1 ELSE 0 END", d.id),
        asc: fragment("lower(COALESCE(?, ''))", d.name),
        asc: fragment("COALESCE(?::text, '')", d.id),
        asc: p.name,
        asc: p.id
      )
      |> after_project_cursor(opts[:after])
      |> limit(^(limit + 1))
      |> select([project: p, department: d], {p, d})
      |> Repo.all()

    page = Enum.take(rows, limit)
    entries = Enum.map(page, &elem(&1, 0))

    next_cursor =
      if length(rows) > limit do
        {last, dept} = List.last(page)
        Base.url_encode64(Jason.encode!(page_key(last, dept)), padding: false)
      end

    counts =
      visible
      |> group_by([project: p], p.department_id)
      |> select([project: p], {p.department_id, count(p.id)})
      |> Repo.all()

    %{
      entries: entries,
      next_cursor: next_cursor,
      department_counts: for({id, n} <- counts, not is_nil(id), into: %{}, do: {id, n}),
      unassigned_count: Enum.find_value(counts, 0, fn {id, n} -> if is_nil(id), do: n end)
    }
  end

  defp visible_projects_query(org_id, user_id, text) do
    org_id
    |> Memberships.visible_projects_query(user_id)
    |> matching_projects(text)
  end

  # The sort key of a row, as the page orders rows: [unassigned flag,
  # department name (compared lower-cased by Postgres), department id, name, id].
  defp page_key(%Project{} = project, nil), do: [1, "", "", project.name, project.id]

  defp page_key(%Project{} = project, %Department{} = dept),
    do: [0, dept.name, dept.id, project.name, project.id]

  defp matching_projects(query, text) when is_binary(text) do
    case String.trim(text) do
      "" ->
        query

      text ->
        pattern = "%" <> String.replace(text, ~r/[\\%_]/, "\\\\\\0") <> "%"

        where(
          query,
          [p],
          ilike(p.name, ^pattern) or ilike(p.slug, ^pattern) or
            ilike(p.salix_group_id, ^pattern) or
            exists(
              from(d in Department,
                where: d.id == parent_as(:project).department_id and ilike(d.name, ^pattern)
              )
            )
        )
    end
  end

  defp matching_projects(query, _text), do: query

  defp after_project_cursor(query, cursor) when is_binary(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, decoded} <- Jason.decode(json),
         {:ok, [flag, dept_name, dept_id, name, id]} <- cursor_key(decoded) do
      where(
        query,
        [project: p, department: d],
        fragment(
          "(CASE WHEN ? IS NULL THEN 1 ELSE 0 END, lower(COALESCE(?, '')), COALESCE(?::text, '')) > (?, lower(?), ?)",
          d.id,
          d.name,
          d.id,
          ^flag,
          ^dept_name,
          ^dept_id
        ) or
          (fragment(
             "(CASE WHEN ? IS NULL THEN 1 ELSE 0 END, lower(COALESCE(?, '')), COALESCE(?::text, '')) = (?, lower(?), ?)",
             d.id,
             d.name,
             d.id,
             ^flag,
             ^dept_name,
             ^dept_id
           ) and
             (p.name > ^name or (p.name == ^name and p.id > type(^id, :binary_id))))
      )
    else
      _ -> query
    end
  end

  defp after_project_cursor(query, _cursor), do: query

  defp cursor_key([flag, dept_name, dept_id, name, id])
       when flag in [0, 1] and is_binary(dept_name) and is_binary(dept_id) and is_binary(name) do
    with {:ok, id} <- Ecto.UUID.cast(id), do: {:ok, [flag, dept_name, dept_id, name, id]}
  end

  # A cursor of the release that ordered by name alone: continue after that
  # Project's place in the department order.
  defp cursor_key([name, id]) when is_binary(name) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {%Project{} = project, dept} <-
           Repo.one(
             from(p in Project,
               left_join: d in Department,
               on: d.id == p.department_id,
               where: p.id == ^id,
               select: {p, d}
             )
           ) do
      {:ok, page_key(%{project | name: name}, dept)}
    else
      _ -> :error
    end
  end

  defp cursor_key(_decoded), do: :error

  @doc """
  The restricted kinds (`"cxo"`, `"privacy"`) of which the organization holds
  an active (non-archived) Project, sorted. Each kind has at most one.
  """
  @spec restricted_kinds_in_use(Ecto.UUID.t()) :: [String.t()]
  def restricted_kinds_in_use(org_id) do
    from(p in Project,
      where: p.org_id == ^org_id and is_nil(p.archived_at) and p.kind in ["cxo", "privacy"],
      distinct: true,
      order_by: p.kind,
      select: p.kind
    )
    |> Repo.all()
  end

  @doc """
  Whether a user may create another Agent Swarm in the org. Org owners/admins
  always may; ordinary members may create at most #{@member_project_quota}
  (counted by non-archived projects they created — archiving frees the slot).
  Users without an org membership may not create through the dashboard.
  Under strict Swarm governance only owners may.
  """
  @spec can_create_project?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  # Counts the dashboard's `"standard"` creation path; restricted kinds are
  # created only through `create_project/3` with `opts[:kind]`.
  def can_create_project?(org_id, user_id) do
    case Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id) do
      %{role: "owner"} ->
        true

      %{role: "admin"} ->
        not BridgeForTeams.SwarmGovernance.strict?(org_id)

      %{role: "member"} ->
        not BridgeForTeams.SwarmGovernance.strict?(org_id) and
          not member_quota_reached?(org_id, user_id)

      _ ->
        false
    end
  end

  @doc """
  The Agent Swarm a user's dashboard binds to by default in an org, favouring
  ownership: the first project (by creation time) where the user holds an
  `"admin"` project membership — the role project creators are granted, i.e.
  ownership in this model — then the first project they are a member of at
  all, then (for org owners/admins, who can reach every swarm) the org's first
  project. Archived projects never resolve. Returns `nil` when nothing
  matches, so the dashboard can show its honest empty state instead of
  borrowing someone else's swarm.
  """
  # Only `"standard"` Projects: a dashboard never lands on a restricted one.
  @spec default_project_for_user(Ecto.UUID.t(), Ecto.UUID.t()) :: Project.t() | nil
  def default_project_for_user(org_id, user_id) do
    first_member_project(org_id, user_id, ["admin"]) ||
      first_member_project(org_id, user_id, ProjectMembership.roles()) ||
      org_admin_default_project(org_id, user_id)
  end

  @doc """
  The user's owned Agent Swarm in an org, created on first need.

  "Owned" means an explicit `"admin"` project membership — the role
  `create_project/3` grants creators, i.e. ownership in this model. An
  existing owned swarm (oldest first) is returned untouched, so the call is
  idempotent. Two kinds of broader access deliberately do NOT count:

    * plain membership in someone else's swarm — the point (first-run
      onboarding) is that every user gets a swarm of their own to connect
      integrations to, not that they can see one;
    * the implied project admin org owners/admins hold on every swarm —
      that's access, not ownership, and counting it would mean org admins
      never get a swarm of their own through onboarding.

  When the user owns none, one is created through `create_project/3` — Salix
  group, default router, creator `"admin"` ACL, outbox reconcile — under the
  caller-provided display `name`. The slug is namespaced with the user-id
  suffix (the first 8 hex characters of the user id), so two members whose
  names slugify identically never collide on the org-scoped slug. Under strict
  Swarm governance a user who is not an org owner and owns none gets
  `{:error, :swarm_creation_approval_required}` and nothing is tried.
  """
  @spec ensure_owned_project(Ecto.UUID.t(), Ecto.UUID.t(), String.t()) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t() | term()}
  def ensure_owned_project(org_id, user_id, name) when is_binary(name) and name != "" do
    cond do
      project = first_member_project(org_id, user_id, ["admin"]) ->
        {:ok, project}

      # Under strict Swarm governance someone who is not an owner asks for a
      # Swarm instead; onboarding does not try (and audit) a create for them.
      BridgeForTeams.SwarmGovernance.strict?(org_id) and
          not match?({:ok, "owner"}, Memberships.org_role(org_id, user_id)) ->
        {:error, :swarm_creation_approval_required}

      true ->
        slug =
          case slugify(name) do
            "" -> "swarm-" <> user_suffix(user_id)
            base -> base <> "-" <> user_suffix(user_id)
          end

        create_project(org_id, %{"name" => name, "slug" => slug}, creator_user_id: user_id)
    end
  end

  defp user_suffix(user_id),
    do: user_id |> to_string() |> String.replace("-", "") |> String.slice(0, 8)

  defp first_member_project(org_id, user_id, roles) do
    from(p in Project,
      join: m in ProjectMembership,
      on: m.project_id == p.id,
      where:
        p.org_id == ^org_id and m.user_id == ^user_id and m.role in ^roles and
          is_nil(p.archived_at) and p.kind == "standard",
      order_by: [asc: p.created_at, asc: p.id],
      limit: 1
    )
    |> Repo.one()
  end

  defp org_admin_default_project(org_id, user_id) do
    case Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id) do
      # Under strict Swarm governance an org admin is admin of no Swarm by the
      # org role alone (`BridgeForTeams.SwarmGovernance`).
      %{role: role} when role in ["owner", "admin"] ->
        if BridgeForTeams.SwarmGovernance.org_derived_admin?(org_id, role),
          do: first_standard_project(org_id)

      _no_admin_grant ->
        nil
    end
  end

  defp first_standard_project(org_id) do
    from(p in Project,
      where: p.org_id == ^org_id and is_nil(p.archived_at) and p.kind == "standard",
      order_by: [asc: p.created_at, asc: p.id],
      limit: 1
    )
    |> Repo.one()
  end

  @doc "Update a project."
  @spec update_project(Project.t(), map(), keyword()) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t() | term()}
  def update_project(%Project{} = project, attrs, opts \\ []) do
    attrs = normalize(attrs)
    changeset = Project.changeset(project, attrs)

    if audit_enabled?(opts) do
      update_project_with_audit(project, changeset, attrs, opts)
    else
      Repo.update(changeset)
    end
  end

  @doc """
  Rename a project (the Agent Swarm's user-facing display name). The slug is left
  untouched so existing URLs keep working. Updates the Postgres row and enqueues
  an `update_group` reconcile so the Salix group name stays in sync, both in the
  same transaction (transactional outbox).
  """
  @spec rename_project(Project.t(), String.t(), keyword()) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t() | term()}
  def rename_project(%Project{} = project, name, opts \\ []) do
    changeset = Project.changeset(project, %{"name" => name})

    Repo.transaction(fn ->
      with {:ok, renamed} <- Repo.update(changeset),
           %Organization{} = org <- Repo.get(Organization, renamed.org_id) do
        enqueue_rename(renamed, org)

        with {:ok, _audit} <-
               maybe_record_project_audit("project.renamed", renamed, opts,
                 redacted_diff: %{
                   "name" => %{"from" => project.name, "to" => renamed.name}
                 }
               ) do
          renamed
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      else
        nil -> Repo.rollback(:org_not_found)
        {:error, cs} -> Repo.rollback(cs)
      end
    end)
  end

  @doc """
  Archive a project (soft-delete via `archived_at`). Releases the slug (NULL)
  so an Agent Swarm with the same name can be recreated — archiving is one-way,
  there is no unarchive.
  """
  @spec archive_project(Project.t(), keyword()) :: {:ok, Project.t()} | {:error, term()}
  def archive_project(%Project{} = project, opts \\ []) do
    changeset =
      Project.changeset(project, %{
        "archived_at" => SystemsClock.utc_now(),
        "status" => "archived",
        "slug" => nil
      })

    Repo.transaction(fn ->
      Departments.lock_organization!(project.org_id)
      org = Repo.get!(Organization, project.org_id)
      before_search = Departments.effective_search_group_ids_by_project(project.org_id)

      with {:ok, archived} <- Repo.update(changeset),
           :ok <- Departments.reconcile_after_project_archived(org, archived, before_search),
           :ok <- enqueue_cxo_global_read(archived),
           :ok <- BridgeForTeams.Operators.after_archive(archived),
           {:ok, _cleanup} <-
             Outbox.enqueue("project", archived.id, "delete_group_im_connects", %{
               "tenant_id" => org.salix_tenant_id,
               "group_id" => archived.salix_group_id
             }),
           {:ok, _colab_cleanup} <-
             Outbox.enqueue("project", archived.id, "retire_group_colab", %{
               "tenant_id" => org.salix_tenant_id,
               "group_id" => archived.salix_group_id
             }),
           {:ok, _asc_cleanup} <-
             Outbox.enqueue("project", archived.id, "retire_group_asc", %{
               "tenant_id" => org.salix_tenant_id,
               "group_id" => archived.salix_group_id
             }),
           {:ok, _audit} <-
             maybe_record_project_audit("project.archived", archived, opts,
               redacted_diff: %{
                 "status" => %{"from" => project.status, "to" => archived.status},
                 "archived_at" => %{
                   "from" => project.archived_at,
                   "to" => archived.archived_at
                 },
                 "slug" => %{"from" => project.slug, "to" => archived.slug}
               }
             ) do
        archived
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  The default Task model of the project's Group (`SalixAgent.TaskModel`): the
  model choice a Task runs when the Router names no model and no station. nil
  when the swarm has set none: each Task runs its Worker's model.
  """
  @spec default_task_model(Project.t()) :: {:ok, Models.choice() | nil} | {:error, term()}
  def default_task_model(%Project{salix_group_id: group_id}) when is_binary(group_id),
    do: Client.call_optional(:get_group_task_model, [group_id])

  def default_task_model(%Project{}), do: {:error, :not_provisioned}

  @doc """
  Set the default Task model of the project's Group. The platform model
  (`%{"kind" => "platform", "tier" => "worker"}`) is always allowed; a catalog
  choice must be one the org admins can give to an Agent
  (`Models.allowed?/3`, as the Agent Configure form checks). Salix then checks
  it against the catalog and answers the stored value.
  """
  @spec set_default_task_model(Project.t(), term(), keyword()) ::
          {:ok, Models.choice()} | {:error, term()}
  def set_default_task_model(%Project{} = project, choice, opts \\ []) do
    with %Organization{} = org <- Repo.get(Organization, project.org_id) || {:error, :not_found},
         {:ok, choice} <- task_model_choice(org, choice) do
      write_default_task_model(org, project, choice, opts)
    end
  end

  @doc """
  Clear the default Task model of the project's Group: each Task that names no
  model runs its Worker's model again (the platform model unless the Worker has
  its own). Answers `{:ok, nil}`.
  """
  @spec clear_default_task_model(Project.t(), keyword()) :: {:ok, nil} | {:error, term()}
  def clear_default_task_model(%Project{} = project, opts \\ []) do
    with %Organization{} = org <- Repo.get(Organization, project.org_id) || {:error, :not_found} do
      write_default_task_model(org, project, nil, opts)
    end
  end

  defp write_default_task_model(org, project, choice, opts) do
    with {:ok, previous} <- default_task_model(project),
         {:ok, stored} <-
           Client.call_optional(:put_group_task_model, [
             org.salix_tenant_id,
             project.salix_group_id,
             choice
           ]),
         {:ok, _audit} <-
           maybe_record_project_audit("project.default_task_model_changed", project, opts,
             redacted_diff: %{
               "default_task_model" => %{
                 "from" => previous && Models.key(previous),
                 "to" => stored && Models.key(stored)
               }
             }
           ) do
      {:ok, stored}
    end
  end

  @doc """
  The default place to run Tasks of the project's Group
  (`SalixAgent.TaskPlace`): where a Task runs when the Router names no place.
  nil when the swarm has set none: inside Salix.
  """
  @spec default_task_place(Project.t()) :: {:ok, map() | nil} | {:error, term()}
  def default_task_place(%Project{salix_group_id: group_id}) when is_binary(group_id),
    do: Client.call_optional(:get_group_task_place, [group_id])

  def default_task_place(%Project{}), do: {:error, :not_provisioned}

  @doc """
  Set the default place to run Tasks of the project's Group: inside Salix,
  the swarm's Cloud VM while it is enabled, or one of its stations that takes
  Tasks (`BridgeForTeams.Agents.task_place/2`). Salix answers the stored value.
  During a rolling release a Salix node of the release before answers
  `{:error, :unavailable}`: nothing is stored, and the admin saves again.
  """
  @spec set_default_task_place(Project.t(), term(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def set_default_task_place(%Project{} = project, place, opts \\ []) do
    with %Organization{} = org <- Repo.get(Organization, project.org_id) || {:error, :not_found},
         {:ok, place} <- BridgeForTeams.Agents.task_place(project, place),
         {:ok, previous} <- default_task_place(project),
         {:ok, stored} <-
           Client.call_optional(:put_group_task_place, [
             org.salix_tenant_id,
             project.salix_group_id,
             place
           ]),
         {:ok, _audit} <-
           maybe_record_project_audit("project.default_task_place_changed", project, opts,
             redacted_diff: %{
               "default_task_place" => %{"from" => place_key(previous), "to" => place_key(stored)}
             }
           ) do
      {:ok, stored}
    end
  end

  defp place_key(%{"kind" => "station", "device_id" => device_id}), do: "station:" <> device_id
  defp place_key(%{"kind" => kind}), do: kind
  defp place_key(nil), do: nil

  @platform_task_model %{"kind" => "platform", "tier" => "worker"}

  defp task_model_choice(_org, @platform_task_model), do: {:ok, @platform_task_model}

  defp task_model_choice(org, %{"kind" => "catalog"} = choice) do
    choice = Models.normalize(choice)

    if Models.allowed?(org, choice, Models.catalog()),
      do: {:ok, choice},
      else: {:error, :model_not_allowed}
  end

  defp task_model_choice(_org, _choice), do: {:error, :invalid_model_configuration}

  @doc "Record a failed or denied project write attempt without mutating projects."
  @spec record_project_write_attempt(
          Project.t() | {:org, Ecto.UUID.t()} | Ecto.UUID.t(),
          String.t(),
          String.t(),
          term(),
          keyword(),
          keyword()
        ) ::
          {:ok, term()} | {:error, term()}
  def record_project_write_attempt(scope, action, result, reason, opts \\ [], extra \\ [])

  def record_project_write_attempt(scope, action, result, reason, opts, extra) do
    if audit_enabled?(opts) do
      with {:ok, org_id, project} <- project_write_attempt_scope(scope) do
        Observability.record_audit(%{
          org_id: org_id,
          actor_user_id: Keyword.get(opts, :actor_user_id),
          actor_label: Keyword.get(opts, :actor_label),
          action: action,
          resource_type: "project",
          resource_id: Keyword.get(extra, :resource_id, project && project.id),
          resource_label:
            Keyword.get(extra, :resource_label, project_write_attempt_label(project)),
          result: result,
          reason_class: failure_reason_class(reason),
          request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
          metadata: project_write_attempt_metadata(project, reason, extra),
          redacted_diff: Keyword.get(extra, :redacted_diff, %{})
        })
      end
    else
      {:ok, nil}
    end
  end

  # ---- internal ----

  defp put_actor_from_creator(opts, nil), do: opts

  defp put_actor_from_creator(opts, creator_user_id) do
    Keyword.put_new(opts, :actor_user_id, creator_user_id)
  end

  defp maybe_record_project_create_failure({:ok, _project} = result, _org_id, _attrs, _opts),
    do: result

  defp maybe_record_project_create_failure({:error, reason} = result, org_id, attrs, opts) do
    outcome = if reason == :swarm_creation_approval_required, do: "denied", else: "failed"

    _ =
      record_project_write_attempt({:org, org_id}, "project.created", outcome, reason, opts,
        metadata: %{"attempted_fields" => project_write_attempt_fields(attrs)}
      )

    result
  end

  defp update_project_with_audit(project, changeset, attrs, opts) do
    case Repo.transaction(fn ->
           case Repo.update(changeset) do
             {:ok, updated} ->
               case maybe_record_project_audit("project.updated", updated, opts,
                      redacted_diff: project_update_diff(project, updated, attrs)
                    ) do
                 {:ok, _audit} -> updated
                 {:error, reason} -> Repo.rollback({:audit_failed, reason})
               end

             {:error, changeset} ->
               Repo.rollback({:update_failed, changeset})
           end
         end) do
      {:ok, updated} ->
        {:ok, updated}

      {:error, {:update_failed, changeset}} ->
        _ =
          record_project_write_attempt(project, "project.updated", "failed", changeset, opts,
            metadata: %{"attempted_fields" => project_write_attempt_fields(attrs)}
          )

        {:error, changeset}

      {:error, {:audit_failed, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_record_project_audit(action, %Project{} = project, opts, extra \\ []) do
    if audit_enabled?(opts) do
      Observability.record_audit(%{
        org_id: project.org_id,
        actor_user_id: Keyword.get(opts, :actor_user_id),
        actor_label: Keyword.get(opts, :actor_label),
        action: action,
        resource_type: "project",
        resource_id: project.id,
        resource_label: project.name,
        result: "ok",
        request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
        metadata: project_audit_metadata(project),
        redacted_diff: Keyword.get(extra, :redacted_diff, %{})
      })
    else
      {:ok, nil}
    end
  end

  defp project_update_diff(old, updated, attrs) do
    attrs
    |> project_write_attempt_fields()
    |> Enum.reduce(%{}, fn field, diff ->
      old_value = project_audit_field(old, field)
      new_value = project_audit_field(updated, field)

      if old_value == new_value do
        diff
      else
        Map.put(diff, field, %{"from" => old_value, "to" => new_value})
      end
    end)
  end

  defp project_write_attempt_fields(attrs) do
    attrs
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> Enum.filter(&(&1 in ["name", "slug", "status", "archived_at"]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp project_audit_field(%Project{} = project, "name"), do: project.name
  defp project_audit_field(%Project{} = project, "slug"), do: project.slug
  defp project_audit_field(%Project{} = project, "status"), do: project.status
  defp project_audit_field(%Project{} = project, "archived_at"), do: project.archived_at
  defp project_audit_field(_project, _field), do: nil

  defp project_audit_metadata(%Project{} = project) do
    %{
      "project_id" => project.id,
      "project_name" => project.name,
      "project_slug" => project.slug,
      "salix_group_id" => project.salix_group_id,
      "status" => project.status
    }
  end

  defp project_write_attempt_scope(%Project{} = project), do: {:ok, project.org_id, project}

  defp project_write_attempt_scope({:org, org_id}) when is_binary(org_id), do: {:ok, org_id, nil}

  defp project_write_attempt_scope(project_id) when is_binary(project_id) do
    case Repo.get(Project, project_id) do
      %Project{} = project -> {:ok, project.org_id, project}
      nil -> {:error, :project_not_found}
    end
  end

  defp project_write_attempt_scope(_scope), do: {:error, :project_not_found}

  defp project_write_attempt_metadata(project, reason, extra) do
    base =
      case project do
        %Project{} = project -> project_audit_metadata(project)
        nil -> %{}
      end

    base
    |> Map.merge(%{
      "write_attempt" => true,
      "reason_class" => failure_reason_class(reason),
      "validation_fields" => validation_fields(reason)
    })
    |> Map.merge(Keyword.get(extra, :metadata, %{}))
    |> compact_metadata()
  end

  defp failure_reason_class(%Ecto.Changeset{}), do: "validation_failed"
  defp failure_reason_class(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_reason_class({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_reason_class({reason, _detail}) when is_binary(reason), do: reason
  defp failure_reason_class(_reason), do: "unknown"

  defp validation_fields(%Ecto.Changeset{} = changeset) do
    changeset.errors
    |> Keyword.keys()
    |> Enum.map(&Atom.to_string/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp validation_fields(_reason), do: []

  defp project_write_attempt_label(%Project{} = project), do: project.name
  defp project_write_attempt_label(nil), do: "Project write attempt"

  defp compact_metadata(metadata) do
    metadata
    |> Enum.reject(fn {_key, value} -> value in [nil, [], %{}] end)
    |> Map.new()
  end

  defp audit_enabled?(opts) do
    Keyword.get(opts, :audit, false) ||
      present?(Keyword.get(opts, :actor_user_id)) ||
      present?(Keyword.get(opts, :actor_label))
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # The default Router gets a copy of the org Router default model
  # (`BridgeForTeams.Models`). Without one it follows the platform Router
  # model, so a platform change applies without touching the Agent.
  defp insert_default_router(%Project{} = project, %Organization{} = org, system_prompt) do
    attrs =
      %{
        "project_id" => project.id,
        "salix_agent_id" => Ids.new_agent_id(project.salix_group_id),
        "role" => "router",
        "slot" => "router",
        "name" => "Router"
      }
      |> maybe_put("model", BridgeForTeams.Models.default_for(org, "router"))
      |> maybe_put("system_prompt", system_prompt)

    %Agent{}
    |> Agent.changeset(attrs)
    |> BridgeForTeams.Agents.insert_association()
  end

  # The quota only binds ordinary org members; owners/admins and creators with
  # no membership row (system paths such as seeds, tests, or the console — the
  # dashboard requires an org membership to reach project creation) pass.
  #
  # The membership row is locked FOR UPDATE (we run inside the create
  # transaction) so concurrent creates by the same member serialize here: a
  # plain count-then-insert would let two racing transactions both see the
  # quota as free. The second acquirer waits for the first to commit and then
  # counts its committed project.
  defp check_member_quota(_org_id, nil, _opts), do: :ok

  defp check_member_quota(org_id, creator_user_id, opts) do
    if Keyword.get(opts, :approved_by) != nil,
      do: :ok,
      else: check_member_quota(org_id, creator_user_id)
  end

  defp check_member_quota(org_id, creator_user_id) do
    membership =
      from(m in OrgMembership,
        where: m.org_id == ^org_id and m.user_id == ^creator_user_id,
        lock: "FOR UPDATE"
      )
      |> Repo.one()

    case membership do
      %{role: "member"} ->
        if member_quota_reached?(org_id, creator_user_id) do
          {:error, :project_quota_reached}
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  defp member_quota_reached?(org_id, user_id) do
    created =
      from(p in Project,
        where: p.org_id == ^org_id and p.created_by_user_id == ^user_id and is_nil(p.archived_at)
      )
      |> Repo.aggregate(:count)

    created >= @member_project_quota
  end

  defp maybe_insert_creator_acl(_project, nil), do: {:ok, nil}
  defp maybe_insert_creator_acl(%Project{kind: "privacy"}, _creator_user_id), do: {:ok, nil}

  defp maybe_insert_creator_acl(%Project{} = project, creator_user_id) do
    %ProjectMembership{}
    |> ProjectMembership.changeset(%{
      "project_id" => project.id,
      "user_id" => creator_user_id,
      "role" => "admin"
    })
    |> Repo.insert()
  end

  # Create the project's Salix group inside the org's tenant. (The org's tenant
  # itself is created by Orgs.create_org's reconcile.) The Salix group validates
  # router references, so the router assignment is enqueued after create_agent.
  defp enqueue_create(
         %Project{} = project,
         %Organization{} = org,
         %Agent{} = router,
         initial_search_group_ids,
         opts
       ) do
    approved? = Keyword.get(opts, :approved_by) != nil

    base = SystemsClock.timestamp(:utc_datetime_usec)

    group_attrs =
      %{
        "group_id" => project.salix_group_id,
        "tenant_id" => org.salix_tenant_id,
        "name" => project.name,
        "billing_owner" => group_billing_owner(org, project, router.salix_agent_id)
      }
      |> put_project_kind(project)
      |> put_governance(project, org)
      |> put_approved_locks(project, approved?)
      |> then(fn map ->
        if initial_search_group_ids == [],
          do: map,
          else: Map.put(map, "search_group_ids", initial_search_group_ids)
      end)

    payload = %{"attrs" => group_attrs}

    {:ok, _} =
      Outbox.enqueue("project", project.id, "create_group", payload,
        created_at: DateTime.add(base, 0, :microsecond)
      )

    enqueue_default_router(project, org, router, DateTime.add(base, 1, :microsecond))
    enqueue_group_router(project, org, router, DateTime.add(base, 2, :microsecond))

    if approved? and project.kind == "standard",
      do: enqueue_inbound_principals_row(project, DateTime.add(base, 3, :microsecond)),
      else: enqueue_inbound_principals(project, org, DateTime.add(base, 3, :microsecond))

    :ok
  end

  # Under strict Swarm governance (`BridgeForTeams.SwarmGovernance`) a new
  # `"standard"` Group starts with its memory writes locked, nobody named, and
  # knows the switch. Outside it the Group is made as before.
  defp put_governance(attrs, %Project{kind: "standard"}, %Organization{} = org) do
    if BridgeForTeams.SwarmGovernance.strict?(org.id) do
      attrs
      |> Map.put("memory_writers", %{"restricted" => true, "writers" => []})
      |> Map.put("strict_governance", true)
    else
      attrs
    end
  end

  defp put_governance(attrs, _project, _org), do: attrs

  # A Swarm an owner approved (`BridgeForTeams.ProjectCreationRequests`)
  # starts with its inbound whitelist on (only its lead is heard until the
  # lead names others) and its memory writes locked; an owner's direct create
  # keeps the default of `put_governance/3`. Its first inbound principal sync writes the
  # lead.
  defp put_approved_locks(attrs, %Project{kind: "standard"}, true) do
    attrs
    |> Map.put("inbound_whitelist", %{"restricted" => true, "members" => []})
    |> Map.put("memory_writers", %{"restricted" => true, "writers" => []})
  end

  defp put_approved_locks(attrs, _project, _approved?), do: attrs

  # A `"cxo"` Group starts locked with no members; this row writes the
  # Organization owners in as soon as the Group exists
  # (`BridgeForTeams.InboundPrincipals`).
  # Under strict Swarm governance a new `"standard"` Group gets its lead the
  # same way.
  defp enqueue_inbound_principals(%Project{kind: kind} = project, org, ts)
       when kind == "cxo" or kind == "standard" do
    if kind == "cxo" or BridgeForTeams.SwarmGovernance.strict?(org.id),
      do: enqueue_inbound_principals_row(project, ts),
      else: :ok
  end

  defp enqueue_inbound_principals(_project, _org, _ts), do: :ok

  defp enqueue_inbound_principals_row(project, ts) do
    {:ok, _} =
      Outbox.enqueue(
        "project",
        project.id,
        BridgeForTeams.InboundPrincipals.op(),
        %{"project_id" => project.id},
        created_at: ts
      )
  end

  # A `"standard"` Swarm is a CXO global read target and a `"cxo"` Swarm
  # carries its flag (`BridgeForTeams.CxoGlobalRead`): while the switch is
  # on, the org's answer changes when either is created or archived. Both
  # callers hold the organization row lock, as turning the switch on does.
  defp enqueue_cxo_global_read(%Project{kind: kind, org_id: org_id})
       when kind in ["standard", "cxo"],
       do: BridgeForTeams.CxoGlobalRead.enqueue_if_on(org_id)

  defp enqueue_cxo_global_read(_project), do: :ok

  # The Group holds the Project's kind from its creation on; the kind never
  # changes, so nothing updates it later. A `"standard"` Group carries no
  # `project_kind` (`SalixIM.LarkSuiteInboundGate` reads its absence as
  # `"standard"`), so a release that does not know the field still creates it.
  # A `"cxo"` Group is created with its inbound whitelist on and no members:
  # `Salix.Control.Groups` sets it from the kind.
  defp put_project_kind(attrs, %Project{kind: "standard"}), do: attrs
  defp put_project_kind(attrs, %Project{kind: kind}), do: Map.put(attrs, "project_kind", kind)

  defp enqueue_default_router(%Project{} = project, %Organization{} = org, %Agent{} = router, ts) do
    attrs =
      %{
        "agent_id" => router.salix_agent_id,
        "group_id" => project.salix_group_id,
        "tenant_id" => org.salix_tenant_id,
        "role" => router.role,
        "name" => router.salix["name"]
      }
      |> maybe_put("model", router.salix["model"])
      |> maybe_put("system_prompt", router.salix["system_prompt"])

    {:ok, _} =
      Outbox.enqueue("agent", router.id, "create_owned_agent", %{"attrs" => attrs},
        created_at: ts
      )
  end

  defp enqueue_group_router(%Project{} = project, %Organization{} = org, %Agent{} = router, ts) do
    payload = %{
      "group_id" => project.salix_group_id,
      "tenant_id" => org.salix_tenant_id,
      "attrs" => %{
        "router_agent_id" => router.salix_agent_id,
        "billing_owner" => group_billing_owner(org, project, router.salix_agent_id)
      }
    }

    {:ok, _} = Outbox.enqueue("project", project.id, "update_group", payload, created_at: ts)
  end

  # Propagate a renamed project's display name to its Salix group.
  defp enqueue_rename(%Project{} = project, %Organization{} = org) do
    payload = %{
      "group_id" => project.salix_group_id,
      "tenant_id" => org.salix_tenant_id,
      "attrs" => %{"name" => project.name}
    }

    {:ok, _} = Outbox.enqueue("project", project.id, "update_group", payload)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp normalize(attrs) when is_map(attrs) do
    Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
  end

  defp group_billing_owner(%Organization{} = org, %Project{} = project, router_agent_id) do
    %{
      "billing_account_id" => org.billing_account_id,
      "surface" => "bridge",
      "vm_profile_key" => "cf-standard-2",
      "product_owner_type" => "organization",
      "product_owner_id" => org.id,
      "project_id" => project.id,
      "salix_tenant_id" => org.salix_tenant_id,
      "salix_group_id" => project.salix_group_id,
      "router_agent_id" => router_agent_id,
      "charge_policy" => "platform_paid"
    }
  end

  # Derive a URL slug from the name when one isn't supplied. Callers that pass an
  # explicit slug keep it untouched.
  defp ensure_slug(%{"slug" => slug} = attrs) when is_binary(slug) and slug != "", do: attrs

  defp ensure_slug(%{"name" => name} = attrs) when is_binary(name) do
    case slugify(name) do
      "" -> attrs
      slug -> Map.put(attrs, "slug", slug)
    end
  end

  defp ensure_slug(attrs), do: attrs

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.trim("-")
  end

  @backfill_default_page_size 100

  @doc """
  Backfills durable `"non_team"` group ownership markers into `SalixStore.TenantConfigs`
  for all existing BFT projects (skipping any `salix_group_id` in `team_group_ids`, and
  never overwriting an existing `"team"` marker).
  Returns `{:error, reason}` when required repositories are unavailable instead of
  silently reporting zero.
  """
  @spec backfill_non_team_group_markers(MapSet.t(String.t())) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def backfill_non_team_group_markers(team_group_ids \\ MapSet.new()) do
    drain_non_team_group_marker_pages(nil, team_group_ids, 0)
  end

  defp drain_non_team_group_marker_pages(after_id, team_group_ids, total) do
    case backfill_non_team_group_markers_page(after_id, team_group_ids: team_group_ids) do
      {:ok, %{processed: n, next: nil}} ->
        {:ok, total + n}

      {:ok, %{processed: n, next: next_id}} ->
        drain_non_team_group_marker_pages(next_id, team_group_ids, total + n)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  One keyset-paginated slice of BFT project `"non_team"` group ownership marker
  backfill ordered by `project.id`. Existing `"team"` markers are preserved without
  needing an unbounded cross-node `team_group_ids` set.
  """
  @spec backfill_non_team_group_markers_page(String.t() | nil, keyword()) ::
          {:ok, %{processed: non_neg_integer(), next: String.t() | nil}} | {:error, term()}
  def backfill_non_team_group_markers_page(after_id \\ nil, opts \\ []) do
    salix_ready? =
      (Code.ensure_loaded?(SalixStore.TenantConfigs) and
         not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo))) or
        not is_nil(find_salix_store_peer())

    limit =
      opts
      |> Keyword.get(
        :limit,
        SystemsRuntime.get_env(
          :comma,
          :group_ownership_markers_page_size,
          @backfill_default_page_size
        )
      )
      |> max(1)

    team_group_ids = Keyword.get(opts, :team_group_ids, MapSet.new())

    cond do
      is_nil(SystemsRuntime.Proc.whereis(Repo)) ->
        {:error, :bft_repo_unavailable}

      not salix_ready? ->
        {:error, :salix_store_unavailable}

      true ->
        base =
          from(p in Project,
            join: o in Organization,
            on: o.id == p.org_id,
            where:
              not is_nil(o.salix_tenant_id) and o.salix_tenant_id != "" and
                not is_nil(p.salix_group_id) and p.salix_group_id != "",
            order_by: [asc: p.id],
            limit: ^limit,
            select: {o.salix_tenant_id, %Project{id: p.id, salix_group_id: p.salix_group_id}}
          )

        query =
          case after_id do
            id when is_binary(id) and id != "" ->
              case Ecto.UUID.cast(id) do
                {:ok, uuid} -> from([p, o] in base, where: p.id > ^uuid)
                :error -> base
              end

            _ ->
              base
          end

        rows = Repo.all(query)

        with {:ok, count} <-
               Enum.reduce_while(rows, {:ok, 0}, fn {tenant_id, project}, {:ok, acc} ->
                 if MapSet.member?(team_group_ids, project.salix_group_id) do
                   {:cont, {:ok, acc}}
                 else
                   case record_non_team_group_marker_preserving_team(tenant_id, project) do
                     :ok -> {:cont, {:ok, acc + 1}}
                     :skipped_team -> {:cont, {:ok, acc}}
                     {:error, reason} -> {:halt, {:error, reason}}
                   end
                 end
               end) do
          next =
            if length(rows) == limit do
              {_tid, last_project} = List.last(rows)
              last_project.id
            else
              nil
            end

          {:ok, %{processed: count, next: next}}
        end
    end
  rescue
    DBConnection.OwnershipError -> {:ok, %{processed: 0, next: nil}}
    err -> {:error, err}
  catch
    :exit, reason -> {:error, reason}
  end

  defp record_non_team_group_marker_preserving_team(
         tenant_id,
         %Project{salix_group_id: group_id} = project
       ) do
    case get_salix_tenant_config(tenant_id, "team_workspace_group:" <> group_id) do
      {:ok, %{"value" => %{"kind" => "team"}}} ->
        :skipped_team

      {:ok, _existing} ->
        record_non_team_group_marker(tenant_id, project)

      {:error, :not_found} ->
        record_non_team_group_marker(tenant_id, project)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_salix_tenant_config(tenant_id, name) do
    cond do
      Code.ensure_loaded?(SalixStore.TenantConfigs) and
          not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo)) ->
        SalixStore.TenantConfigs.get(tenant_id, name)

      peer = find_salix_store_peer() ->
        :erpc.call(peer, SalixStore.TenantConfigs, :get, [tenant_id, name], 5_000)

      true ->
        {:error, :salix_store_unavailable}
    end
  rescue
    DBConnection.OwnershipError -> {:error, :not_found}
    err -> {:error, err}
  catch
    :exit, reason -> {:error, reason}
  end

  defp record_non_team_group_marker(tenant_id, %Project{id: project_id, salix_group_id: group_id})
       when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    payload = %{
      "tenant_id" => tenant_id,
      "name" => "team_workspace_group:" <> group_id,
      "value" => %{
        "kind" => "non_team",
        "project_id" => project_id
      }
    }

    cond do
      Code.ensure_loaded?(SalixStore.TenantConfigs) and
          not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo)) ->
        {:ok, _} = SalixStore.TenantConfigs.put(payload)
        :ok

      peer = find_salix_store_peer() ->
        case :erpc.call(peer, SalixStore.TenantConfigs, :put, [payload], 5_000) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
          other -> {:error, other}
        end

      true ->
        {:error, :salix_store_unavailable}
    end
  rescue
    DBConnection.OwnershipError -> :ok
    err -> {:error, err}
  catch
    :exit, reason -> {:error, reason}
  end

  defp record_non_team_group_marker(_tenant_id, _project), do: :ok

  defp find_salix_store_peer do
    Enum.find(Node.list(:visible), fn node ->
      try do
        :erpc.call(node, Process, :whereis, [SalixStore.Repo], 1_500) != nil
      rescue
        _ -> false
      catch
        _, _ -> false
      end
    end)
  end
end
