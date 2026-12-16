defmodule BridgeForTeams.Memberships do
  @moduledoc """
  Membership & RBAC context (design §6, §7). Resolves `user → org_memberships →
  project_memberships` and enforces roles. Authorization happens here before any
  Salix-facing action.

  ## Role model

  Org roles (ranked): `owner` > `admin` > `member`.
  Project roles (ranked): `admin` > `user`.

  A user's *effective* project role on a `"standard"` Project is the higher of
  their explicit project grant and the role their org membership implies (org
  owner/admin ⇒ project admin; org member does not imply Agent Swarm access).
  Under the organization's strict Swarm governance
  (`BridgeForTeams.SwarmGovernance`) only an org owner's role implies it, and
  a `"standard"` Project has at most one explicit `"admin"`.

  ## Restricted kinds

  A `"cxo"` or `"privacy"` Project (`restricted_kinds/0`) exists only for the
  org `owner`. The owner is its admin; nobody else has a role on it, an
  explicit grant included, and no grant may be written for anyone but an
  owner (`"cxo"`) or for anyone at all (`"privacy"`). Every Project list,
  detail and aggregate goes through `project_role/2`,
  `visible_projects_query/2` or `kind_visible?/2`. The conversations of a
  `"privacy"` Project are readable by nobody (`conversations_readable?/1`).

  ## Inbound principals

  A write that changes who holds an explicit `"admin"` grant, or who owns the
  org, enqueues a sync of the affected Projects' inbound principals in its
  own transaction (`BridgeForTeams.InboundPrincipals`).
  """
  import Ecto.Query

  alias BridgeForTeams.{
    InboundPrincipals,
    Observability,
    Repo,
    StationMembers,
    SwarmGovernance,
    TeamWorkspaceProjection
  }

  alias BridgeForTeams.Schema.{
    Organization,
    OrgMembership,
    OrgSsoIdentity,
    Project,
    ProjectMembership
  }

  @org_rank %{"owner" => 3, "admin" => 2, "member" => 1}
  @project_rank %{"admin" => 2, "user" => 1}
  @restricted_kinds ~w(cxo privacy)

  @doc """
  Add or update a user's org membership/role. Refuses `:last_owner` when the
  change would demote the org's only owner (checked under the org row lock).
  """
  @spec put_org_member(Ecto.UUID.t(), Ecto.UUID.t(), String.t(), keyword()) ::
          {:ok, OrgMembership.t()} | {:error, Ecto.Changeset.t() | atom()}
  def put_org_member(org_id, user_id, role, opts \\ []) do
    Repo.transaction(fn ->
      org =
        Repo.one!(
          from(o in BridgeForTeams.Schema.Organization,
            where: o.id == ^org_id,
            lock: "FOR UPDATE"
          )
        )

      existing = Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id)

      with :ok <- available_seat(org, existing),
           :ok <- ensure_owner_kept(org_id, existing, role),
           {:ok, membership} <- do_put_org_member(org_id, user_id, role, opts),
           :ok <- TeamWorkspaceProjection.after_member_role_change(existing, membership),
           :ok <- after_owner_change(org_id, existing && existing.role, membership.role),
           :ok <- after_member_joined(org_id, user_id, existing) do
        membership
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # Who owns the org is the whitelist of its `"cxo"` Project
  # (`BridgeForTeams.InboundPrincipals`).
  defp after_owner_change(_org_id, role, role), do: :ok

  defp after_owner_change(org_id, old_role, new_role) when "owner" in [old_role, new_role],
    do: InboundPrincipals.enqueue_org_cxo(org_id)

  defp after_owner_change(_org_id, _old_role, _new_role), do: :ok

  # A lead who left the org and comes back leads again: their grants stayed.
  defp after_member_joined(org_id, user_id, nil),
    do: InboundPrincipals.enqueue_led_by(org_id, user_id)

  defp after_member_joined(_org_id, _user_id, _existing), do: :ok

  # An explicit lead's grant is a lead principal of the Project
  # (`BridgeForTeams.InboundPrincipals`).
  defp after_lead_change(_project_id, role, role), do: :ok

  defp after_lead_change(project_id, old_role, new_role) when "admin" in [old_role, new_role],
    do: InboundPrincipals.enqueue(project_id)

  defp after_lead_change(_project_id, _old_role, _new_role), do: :ok

  defp ensure_owner_kept(org_id, %OrgMembership{role: "owner"}, role) when role != "owner" do
    if count_org_owners(org_id) <= 1, do: {:error, :last_owner}, else: :ok
  end

  defp ensure_owner_kept(_org_id, _existing, _role), do: :ok

  defp available_seat(_org, %OrgMembership{}), do: :ok

  defp available_seat(org, nil) do
    case BillingCore.TeamsAccess.check(org.billing_account_id) do
      {:ok, :unmanaged} ->
        :ok

      {:ok, :self_serve} ->
        BridgeForTeams.TeamWorkspaceSeats.check_capacity(org, :join)

      {:ok, _seats} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp do_put_org_member(org_id, user_id, role, opts) do
    existing = Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id)

    changeset =
      (existing || %OrgMembership{})
      |> OrgMembership.changeset(%{org_id: org_id, user_id: user_id, role: role})

    insert_or_update_with_optional_audit(
      changeset,
      opts,
      fn membership -> record_org_member_audit(org_id, user_id, existing, membership, opts) end
    )
  end

  @doc """
  Add or update a user's project membership/role. Refuses
  `:restricted_project_grant` for a `"privacy"` Project, and for a `"cxo"`
  Project unless the user is an org owner. Under strict Swarm governance an
  `"admin"` grant on a `"standard"` Project that someone else already leads
  is `:swarm_lead_exists` (`SwarmGovernance.ensure_single_lead/2`).
  """
  @spec put_project_member(Ecto.UUID.t(), Ecto.UUID.t(), String.t(), keyword()) ::
          {:ok, ProjectMembership.t()}
          | {:error, Ecto.Changeset.t() | :restricted_project_grant | :swarm_lead_exists}
  def put_project_member(project_id, user_id, role, opts \\ []) do
    with :ok <- grantable(project_id, user_id) do
      if role == "admin",
        do: put_project_lead(project_id, user_id, opts),
        else: do_put_project_member(project_id, user_id, role, opts)
    end
  end

  # The lead check and the grant commit together, under the locks the check
  # takes.
  defp put_project_lead(project_id, user_id, opts) do
    Repo.transaction(fn ->
      with :ok <- SwarmGovernance.ensure_single_lead(project_id, user_id),
           {:ok, membership} <- do_put_project_member(project_id, user_id, "admin", opts) do
        membership
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # A `"privacy"` Project takes no grant; a `"cxo"` one only an org owner's.
  defp grantable(project_id, user_id) do
    from(p in Project,
      left_join: m in OrgMembership,
      on: m.org_id == p.org_id and m.user_id == ^user_id,
      where: p.id == ^project_id,
      select: {p.kind, m.role}
    )
    |> Repo.one()
    |> case do
      {"privacy", _role} -> {:error, :restricted_project_grant}
      {"cxo", "owner"} -> :ok
      {"cxo", _role} -> {:error, :restricted_project_grant}
      _standard_or_missing -> :ok
    end
  end

  defp do_put_project_member(project_id, user_id, role, opts) do
    existing = Repo.get_by(ProjectMembership, project_id: project_id, user_id: user_id)

    changeset =
      (existing || %ProjectMembership{})
      |> ProjectMembership.changeset(%{project_id: project_id, user_id: user_id, role: role})

    insert_or_update_with_optional_audit(
      changeset,
      opts,
      fn membership ->
        record_project_member_audit(project_id, user_id, existing, membership, opts)
      end,
      fn membership ->
        after_lead_change(project_id, existing && existing.role, membership.role)
      end
    )
  end

  @doc "Fetch a user's org role, if any."
  @spec org_role(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, String.t()} | {:error, :not_found}
  def org_role(org_id, user_id) do
    case Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id) do
      nil -> {:error, :not_found}
      %{role: role} -> {:ok, role}
    end
  end

  @doc "Whether a user can manage at least one organization."
  @spec manages_any_org?(Ecto.UUID.t()) :: boolean()
  def manages_any_org?(user_id) do
    from(m in OrgMembership,
      where: m.user_id == ^user_id and m.role in ["owner", "admin"],
      select: true,
      limit: 1
    )
    |> Repo.exists?()
  end

  @doc """
  Fetch a user's effective project role. On a `"standard"` Project it is the
  higher of the explicit project grant and the org-derived role (org
  owner/admin ⇒ `"admin"`; under strict Swarm governance only an org owner
  ⇒ `"admin"`, so an org admin without a grant has none). On a `"cxo"` or `"privacy"` Project it is
  `"admin"` for an org owner and nothing for anyone else, whatever grant
  they hold. One query.
  """
  @spec project_role(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, String.t()} | {:error, :not_found}
  def project_role(project_id, user_id) do
    project_roles_query(user_id)
    |> where([p], p.id == ^project_id)
    |> Repo.one()
    |> case do
      {_, kind, org_role, explicit, strict} ->
        effective_project_role(kind, org_role, explicit, strict)

      nil ->
        nil
    end
    |> case do
      nil -> {:error, :not_found}
      role -> {:ok, role}
    end
  end

  @doc "Effective roles on the requested Projects for one user, keyed by Project ID."
  @spec project_roles([Ecto.UUID.t()], Ecto.UUID.t()) :: %{Ecto.UUID.t() => String.t()}
  def project_roles([], _user_id), do: %{}

  def project_roles(project_ids, user_id) do
    rows =
      project_roles_query(user_id)
      |> where([p], p.id in ^project_ids)
      |> Repo.all()

    for {id, kind, org_role, explicit, strict} <- rows,
        role = effective_project_role(kind, org_role, explicit, strict),
        into: %{},
        do: {id, role}
  end

  defp project_roles_query(user_id) do
    from(p in Project,
      left_join: om in OrgMembership,
      on: om.org_id == p.org_id and om.user_id == ^user_id,
      left_join: pm in ProjectMembership,
      on: pm.project_id == p.id and pm.user_id == ^user_id,
      left_join: o in Organization,
      on: o.id == p.org_id,
      select: {p.id, p.kind, om.role, pm.role, o.strict_swarm_governance}
    )
  end

  defp effective_project_role(kind, org_role, explicit, strict) do
    cond do
      kind in @restricted_kinds -> if org_role == "owner", do: "admin"
      org_role == "owner" -> max_project_role(explicit, "admin")
      org_role == "admin" and strict != true -> max_project_role(explicit, "admin")
      true -> explicit
    end
  end

  @doc "Whether `user_id` has a role on the Project (`project_role/2`)."
  @spec project_visible?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def project_visible?(project_id, user_id),
    do: match?({:ok, _}, project_role(project_id, user_id))

  @doc "The Project kinds that exist only for the org owner: `\"cxo\"` and `\"privacy\"`."
  @spec restricted_kinds() :: [String.t()]
  def restricted_kinds, do: @restricted_kinds

  @doc "Whether `kind` is a restricted kind (`restricted_kinds/0`)."
  @spec restricted_kind?(term()) :: boolean()
  def restricted_kind?(kind), do: kind in @restricted_kinds

  @doc """
  Whether a holder of `org_role` may see Projects of `kind` in org-wide lists
  and aggregates: every kind for an org `owner`, only `"standard"` for anyone
  else (`nil` for no membership).
  """
  @spec kind_visible?(String.t(), String.t() | nil) :: boolean()
  def kind_visible?(kind, org_role), do: kind in visible_kinds(org_role)

  @doc "The Project kinds `kind_visible?/2` admits for `org_role`."
  @spec visible_kinds(String.t() | nil) :: [String.t()]
  def visible_kinds("owner"), do: Project.kinds()
  def visible_kinds(_org_role), do: ["standard"]

  @doc """
  The Project kinds a holder of `org_role` may converse with or send work
  to (Team Workspace swarms, personal handoffs, Task Requests): those of
  `visible_kinds/1` without `"privacy"`, whose conversations nobody reads.
  """
  @spec conversable_kinds(String.t() | nil) :: [String.t()]
  def conversable_kinds(org_role), do: visible_kinds(org_role) -- ["privacy"]

  @doc """
  The non-archived Projects of `org_id` on which `user_id` has a role
  (`project_role/2`), as a query with the named binding `:project`.
  """
  @spec visible_projects_query(Ecto.UUID.t(), Ecto.UUID.t()) :: Ecto.Query.t()
  def visible_projects_query(org_id, user_id) do
    from(p in Project,
      as: :project,
      where: p.org_id == ^org_id and is_nil(p.archived_at),
      where:
        (p.kind not in ^@restricted_kinds and
           (exists(
              from(m in OrgMembership,
                join: o in Organization,
                on: o.id == m.org_id,
                where:
                  m.org_id == ^org_id and m.user_id == ^user_id and
                    (m.role == "owner" or
                       (m.role == "admin" and not o.strict_swarm_governance))
              )
            ) or
              exists(
                from(m in ProjectMembership,
                  where: m.project_id == parent_as(:project).id and m.user_id == ^user_id
                )
              ))) or
          (p.kind in ^@restricted_kinds and
             exists(
               from(m in OrgMembership,
                 where: m.org_id == ^org_id and m.user_id == ^user_id and m.role == "owner"
               )
             ))
    )
  end

  @doc """
  Whether anyone may read the Project's conversations through CFT. A
  `"privacy"` Project's conversations are readable by nobody, its org owner
  included; the owner keeps only its settings, app bindings and lifecycle.
  """
  @spec conversations_readable?(Project.t()) :: boolean()
  def conversations_readable?(%Project{kind: "privacy"}), do: false
  def conversations_readable?(%Project{}), do: true

  @doc """
  The user ids holding an explicit `"admin"` grant on the Project, ordered.
  Reads only `project_memberships`: it never adds the org-derived role of
  `project_role/2`. For callers that authorize by an explicit assignment.
  """
  @spec explicit_project_admin_ids(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def explicit_project_admin_ids(project_id) do
    from(m in ProjectMembership,
      where: m.project_id == ^project_id and m.role == "admin",
      order_by: [asc: m.created_at, asc: m.user_id],
      select: m.user_id
    )
    |> Repo.all()
  end

  @doc """
  Fetch a user's explicit Agent Swarm grant role, ignoring org-derived access
  (the explicit counterpart of `project_role/2`).
  """
  @spec project_grant(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, String.t()} | {:error, :not_found}
  def project_grant(project_id, user_id) do
    case Repo.get_by(ProjectMembership, project_id: project_id, user_id: user_id) do
      nil -> {:error, :not_found}
      %{role: role} -> {:ok, role}
    end
  end

  @doc """
  Whether a user is authorized for `action` on `resource`. The single RBAC
  decision point used by the web Authorize plug (design §7).

  `resource` is a map carrying the scope and the minimum role required, e.g.:

      authorize(user_id, :manage, %{org_id: id, min_org_role: "admin"})
      authorize(user_id, :write, %{project_id: id, min_project_role: "admin"})

  Defaults: org actions require `member`; project reads require `user` and
  project writes require `admin`.
  """
  @spec authorize(Ecto.UUID.t(), atom(), map()) :: :ok | {:error, :forbidden}
  def authorize(user_id, action, resource) do
    cond do
      project_id = resource[:project_id] || resource["project_id"] ->
        min =
          resource[:min_project_role] ||
            resource["min_project_role"] ||
            default_project_min_role(action)

        check_project(project_id, user_id, min)

      org_id = resource[:org_id] || resource["org_id"] ->
        min = resource[:min_org_role] || resource["min_org_role"] || "member"
        check_org(org_id, user_id, min)

      true ->
        {:error, :forbidden}
    end
  end

  @doc """
  List an org's memberships with their `:user` and org-scoped SSO identities
  preloaded, ordered by org-role rank (owner first) then a stable user label.
  Used by the dashboard members page.
  """
  @spec list_org_members(Ecto.UUID.t()) :: [OrgMembership.t()]
  def list_org_members(org_id) do
    identity_query = from(i in OrgSsoIdentity, where: i.org_id == ^org_id)

    from(m in OrgMembership,
      where: m.org_id == ^org_id,
      join: u in assoc(m, :user),
      preload: [user: {u, org_sso_identities: ^identity_query}]
    )
    |> Repo.all()
    |> Enum.sort_by(fn m -> {-(@org_rank[m.role] || 0), user_sort_key(m.user)} end)
  end

  @doc """
  List explicit Agent Swarm ACL grants with their `:user` preloaded, ordered by
  project-role rank (admin first) then a stable user label.
  """
  @spec list_project_members(Ecto.UUID.t()) :: [ProjectMembership.t()]
  def list_project_members(project_id) do
    from(m in ProjectMembership,
      where: m.project_id == ^project_id,
      join: u in assoc(m, :user),
      preload: [user: u]
    )
    |> Repo.all()
    |> Enum.sort_by(fn m -> {-(@project_rank[m.role] || 0), user_sort_key(m.user)} end)
  end

  @doc """
  List a bounded page of explicit Agent Swarm ACL grants in a stable order, with
  completeness. `:offset` skips that many grants of the same order.
  """
  @spec list_project_members_bounded(Ecto.UUID.t(), 1..100, keyword()) ::
          {:ok,
           %{
             members: [ProjectMembership.t()],
             completeness: :complete | :truncated,
             truncated: boolean()
           }}
  def list_project_members_bounded(project_id, limit, opts \\ [])
      when is_integer(limit) and limit in 1..100 do
    offset = Keyword.get(opts, :offset, 0)

    members =
      from(m in ProjectMembership,
        where: m.project_id == ^project_id,
        join: u in assoc(m, :user),
        order_by: [asc: m.role, asc_nulls_last: u.email, asc_nulls_last: u.name, asc: u.id],
        limit: ^(limit + 1),
        offset: ^offset,
        preload: [user: u]
      )
      |> Repo.all()

    truncated = length(members) > limit

    {:ok,
     %{
       members: Enum.take(members, limit),
       completeness: if(truncated, do: :truncated, else: :complete),
       truncated: truncated
     }}
  end

  @doc """
  At most `limit` of an org's memberships other than `except_user_id`'s, with
  their `:user` preloaded: owners first, then admins, then members, each by
  name and email. One bounded query.
  """
  @spec sample_org_members(Ecto.UUID.t(), Ecto.UUID.t(), 1..100) :: [OrgMembership.t()]
  def sample_org_members(org_id, except_user_id, limit)
      when is_integer(limit) and limit in 1..100 do
    from(m in OrgMembership,
      where: m.org_id == ^org_id and m.user_id != ^except_user_id,
      join: u in assoc(m, :user),
      order_by: [
        asc:
          fragment(
            "CASE ? WHEN 'owner' THEN 0 WHEN 'admin' THEN 1 ELSE 2 END",
            m.role
          ),
        asc_nulls_last: u.name,
        asc_nulls_last: u.email,
        asc: u.id
      ],
      limit: ^limit,
      preload: [user: u]
    )
    |> Repo.all()
  end

  defp user_sort_key(user) do
    [
      user.email,
      user.name,
      user_identity_field(user, :mobile),
      user_identity_field(user, :provider_subject),
      user.id
    ]
    |> Enum.find_value("", fn value ->
      if present?(value), do: String.downcase(String.trim(value))
    end)
  end

  defp user_identity_field(user, field) do
    user
    |> loaded_sso_identities()
    |> Enum.find_value(&Map.get(&1, field))
  end

  defp loaded_sso_identities(%{org_sso_identities: identities}) when is_list(identities),
    do: identities

  defp loaded_sso_identities(_user), do: []

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc "Count the org's memberships."
  @spec count_org_members(Ecto.UUID.t()) :: non_neg_integer()
  def count_org_members(org_id) do
    from(m in OrgMembership, where: m.org_id == ^org_id)
    |> Repo.aggregate(:count, :id)
  end

  @doc "Count the org's owner memberships (used to guard demoting the last owner)."
  @spec count_org_owners(Ecto.UUID.t()) :: non_neg_integer()
  def count_org_owners(org_id) do
    from(m in OrgMembership, where: m.org_id == ^org_id and m.role == "owner")
    |> Repo.aggregate(:count, :id)
  end

  @doc "List the email addresses of active organization owners and admins."
  def org_admin_emails(org_id) do
    from(m in OrgMembership,
      join: u in assoc(m, :user),
      where:
        m.org_id == ^org_id and m.role in ["owner", "admin"] and u.status == "active" and
          not is_nil(u.email) and u.email != "",
      distinct: true,
      select: u.email
    )
    |> Repo.all()
  end

  @doc "Return the email of an active org owner in one indexed query, or nil."
  @spec first_owner_email(Ecto.UUID.t()) :: String.t() | nil
  def first_owner_email(org_id) do
    from(m in OrgMembership,
      join: u in assoc(m, :user),
      where:
        m.org_id == ^org_id and m.role == "owner" and u.status == "active" and
          not is_nil(u.email) and u.email != "",
      order_by: [asc: m.created_at, asc: u.id],
      select: u.email,
      limit: 1
    )
    |> Repo.one()
  end

  @doc """
  Remove an org membership.

  The removal locks the organization row first and refuses `:last_owner`
  when the member is the org's only owner, so two concurrent removals or
  self-leaves cannot leave the org without an owner. It suspends the
  member's Team Comma Workspace binding (`binding_version` bump and durable
  `TeamWorkspaceSync` row) and revokes their station credentials in the same
  transaction, then settles the suspension online after commit.
  """
  @spec remove_org_member(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) ::
          :ok | {:ok, :converged | :pending_sync} | {:error, term()}
  def remove_org_member(org_id, user_id, opts \\ []) do
    case Repo.transaction(fn ->
           case remove_org_member_in_tx(org_id, user_id, opts) do
             {:ok, removal} -> removal
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, removal} ->
        sync_result = settle_org_member_removal(removal)

        if Keyword.get(opts, :return_sync_status, false) do
          {:ok, sync_result}
        else
          :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The transactional part of `remove_org_member/3`, for a caller that already
  holds a transaction (it opens a nested one). Pass the result to
  `settle_org_member_removal/1` after the outer transaction commits.

  Returns `{:error, :not_found}` or `{:error, :last_owner}` without writing.
  """
  @spec remove_org_member_in_tx(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def remove_org_member_in_tx(org_id, user_id, opts \\ []) do
    Repo.transaction(fn ->
      lock_org!(org_id)
      existing = Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id)

      remove_result =
        with :ok <- ensure_owner_kept(org_id, existing, nil) do
          if audit_enabled?(opts) do
            remove_org_member_with_audit(org_id, user_id, opts)
          else
            delete_org_member(org_id, user_id)
          end
        end

      with :ok <- remove_result,
           :ok <- after_owner_change(org_id, existing && existing.role, nil),
           :ok <- InboundPrincipals.enqueue_led_by(org_id, user_id),
           :ok <- BridgeForTeams.Operators.enqueue_led_by(org_id, user_id),
           {:ok, cascade_sync} <-
             BridgeForTeams.TeamWorkspaceBindings.cascade_suspend_in_tx(org_id, user_id, opts) do
        %{
          revocations: StationMembers.revoke_removed(StationMembers.org_groups(org_id), user_id),
          cascade_sync: cascade_sync
        }
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Post-commit work of a removal: tell stations about revoked credentials and
  settle the Team Workspace suspension online (the outbox row retries it).
  """
  @spec settle_org_member_removal(map()) :: :converged | :pending_sync
  def settle_org_member_removal(%{revocations: revocations, cascade_sync: cascade_sync}) do
    SalixStore.Stations.Events.publish(revocations)

    case BridgeForTeams.TeamWorkspaceBindings.settle_cascade_suspend(cascade_sync) do
      {:pending_sync, _reason} -> :pending_sync
      _ -> :converged
    end
  end

  # Serializes every membership write that can change who owns the org
  # (`put_org_member/4` takes the same lock).
  defp lock_org!(org_id) do
    from(o in BridgeForTeams.Schema.Organization,
      where: o.id == ^org_id,
      select: o.id,
      lock: "FOR UPDATE"
    )
    |> Repo.one()

    :ok
  end

  # A removed member's station credentials are checked offline for up to 30
  # days, so the removal also revokes them in the Groups it covers. The Salix
  # rows are written before the removal commits (a failed write rolls it
  # back); stations are told once it has.
  defp revoking_station_credentials(user_id, groups, remove) do
    case Repo.transaction(fn ->
           case remove.() do
             :ok -> StationMembers.revoke_removed(groups.(), user_id)
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, revocations} ->
        SalixStore.Stations.Events.publish(revocations)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp delete_org_member(org_id, user_id) do
    case Repo.transaction(fn ->
           case Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id) do
             nil ->
               Repo.rollback(:not_found)

             %OrgMembership{} = membership ->
               with {:ok, _deleted} <- Repo.delete(membership) do
                 :ok
               else
                 {:error, reason} -> Repo.rollback(reason)
               end
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Remove an explicit Agent Swarm ACL grant."
  @spec remove_project_member(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) :: :ok | {:error, term()}
  def remove_project_member(project_id, user_id, opts \\ []) do
    revoking_station_credentials(
      user_id,
      fn -> StationMembers.project_groups(project_id) end,
      fn ->
        existing = Repo.get_by(ProjectMembership, project_id: project_id, user_id: user_id)

        removed =
          if audit_enabled?(opts) do
            remove_project_member_with_audit(project_id, user_id, opts)
          else
            delete_project_member(project_id, user_id)
          end

        with :ok <- removed,
             do: after_lead_change(project_id, existing && existing.role, nil)
      end
    )
  end

  defp delete_project_member(project_id, user_id) do
    case Repo.transaction(fn ->
           case Repo.get_by(ProjectMembership, project_id: project_id, user_id: user_id) do
             nil ->
               Repo.rollback(:not_found)

             %ProjectMembership{} = membership ->
               with {:ok, _deleted} <- Repo.delete(membership) do
                 :ok
               else
                 {:error, reason} -> Repo.rollback(reason)
               end
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Record a failed or denied Agent Swarm access write attempt without mutating grants."
  @spec record_project_member_write_attempt(
          Ecto.UUID.t(),
          Ecto.UUID.t() | nil,
          String.t(),
          String.t(),
          term(),
          keyword(),
          keyword()
        ) :: {:ok, term()} | {:error, term()}
  def record_project_member_write_attempt(
        project_id,
        target_user_id,
        action,
        result,
        reason,
        opts \\ [],
        extra \\ []
      )

  def record_project_member_write_attempt(
        project_id,
        target_user_id,
        action,
        result,
        reason,
        opts,
        extra
      ) do
    if audit_enabled?(opts) do
      case Repo.get(Project, project_id) do
        %Project{} = project ->
          Observability.record_audit(%{
            org_id: project.org_id,
            actor_user_id: Keyword.get(opts, :actor_user_id),
            actor_label: Keyword.get(opts, :actor_label),
            action: action,
            resource_type: "project_member",
            resource_id: target_user_id,
            resource_label: member_resource_label("project_member", target_user_id),
            result: result,
            reason_class: failure_reason_class(reason),
            request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
            metadata:
              Map.merge(
                member_attempt_metadata(project, target_user_id, reason, extra),
                caller_audit_metadata(opts)
              ),
            redacted_diff: Keyword.get(extra, :redacted_diff, %{})
          })

        nil ->
          {:error, :project_not_found}
      end
    else
      {:ok, nil}
    end
  end

  # ---- internal ----

  # Membership writes run in a transaction so the audit row and the Salix
  # owner-email reconcile row (transactional outbox) commit atomically with
  # the membership itself.
  defp insert_or_update_with_optional_audit(
         changeset,
         opts,
         audit_fun,
         after_write \\ fn _membership -> :ok end
       ) do
    Repo.transaction(fn ->
      with {:ok, membership} <- Repo.insert_or_update(changeset),
           {:ok, _audit} <- maybe_audit(opts, audit_fun, membership),
           :ok <- after_write.(membership) do
        membership
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp maybe_audit(opts, audit_fun, membership) do
    if audit_enabled?(opts), do: audit_fun.(membership), else: {:ok, nil}
  end

  defp remove_org_member_with_audit(org_id, user_id, opts) do
    case Repo.transaction(fn ->
           case Repo.get_by(OrgMembership, org_id: org_id, user_id: user_id) do
             nil ->
               Repo.rollback(:not_found)

             %OrgMembership{} = membership ->
               with {:ok, _deleted} <- Repo.delete(membership),
                    {:ok, _audit} <-
                      record_removed_member_audit(
                        org_id,
                        user_id,
                        membership.role,
                        "org_member.removed",
                        "org_member",
                        opts
                      ) do
                 :ok
               else
                 {:error, reason} -> Repo.rollback(reason)
               end
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp remove_project_member_with_audit(project_id, user_id, opts) do
    case Repo.transaction(fn ->
           case Repo.get_by(ProjectMembership, project_id: project_id, user_id: user_id) do
             nil ->
               Repo.rollback(:not_found)

             %ProjectMembership{} = membership ->
               with %Project{} = project <- Repo.get(Project, project_id),
                    {:ok, _deleted} <- Repo.delete(membership),
                    {:ok, _audit} <-
                      record_removed_member_audit(
                        project.org_id,
                        user_id,
                        membership.role,
                        "project_member.removed",
                        "project_member",
                        opts,
                        project
                      ) do
                 :ok
               else
                 nil -> Repo.rollback(:project_not_found)
                 {:error, reason} -> Repo.rollback(reason)
               end
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_org_member_audit(org_id, user_id, existing, membership, opts) do
    action = if existing, do: "org_member.role_changed", else: "org_member.granted"
    old_role = existing && existing.role

    Observability.record_audit(
      audit_attrs(org_id, action, "org_member", user_id, opts,
        resource_label: "Org member #{short_id(user_id)}",
        metadata: member_metadata(user_id, old_role, membership.role),
        redacted_diff: role_diff(old_role, membership.role)
      )
    )
  end

  defp record_project_member_audit(project_id, user_id, existing, membership, opts) do
    case Repo.get(Project, project_id) do
      %Project{} = project ->
        action = if existing, do: "project_member.role_changed", else: "project_member.granted"
        old_role = existing && existing.role

        Observability.record_audit(
          audit_attrs(project.org_id, action, "project_member", user_id, opts,
            resource_label: "Agent Swarm member #{short_id(user_id)}",
            metadata:
              member_metadata(user_id, old_role, membership.role)
              |> Map.put("project_id", project.id)
              |> Map.put("project_name", project.name),
            redacted_diff: role_diff(old_role, membership.role)
          )
        )

      nil ->
        {:error, :project_not_found}
    end
  end

  defp record_removed_member_audit(org_id, user_id, old_role, action, resource_type, opts) do
    Observability.record_audit(
      audit_attrs(org_id, action, resource_type, user_id, opts,
        resource_label: member_resource_label(resource_type, user_id),
        metadata: member_metadata(user_id, old_role, nil),
        redacted_diff: role_diff(old_role, nil)
      )
    )
  end

  defp record_removed_member_audit(
         org_id,
         user_id,
         old_role,
         action,
         resource_type,
         opts,
         %Project{} = project
       ) do
    Observability.record_audit(
      audit_attrs(org_id, action, resource_type, user_id, opts,
        resource_label: member_resource_label(resource_type, user_id),
        metadata:
          member_metadata(user_id, old_role, nil)
          |> Map.put("project_id", project.id)
          |> Map.put("project_name", project.name),
        redacted_diff: role_diff(old_role, nil)
      )
    )
  end

  defp audit_attrs(org_id, action, resource_type, resource_id, opts, extra) do
    %{
      org_id: org_id,
      actor_user_id: Keyword.get(opts, :actor_user_id),
      actor_label: Keyword.get(opts, :actor_label),
      action: action,
      resource_type: resource_type,
      resource_id: resource_id,
      resource_label: Keyword.fetch!(extra, :resource_label),
      result: "ok",
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata: Map.merge(Keyword.get(extra, :metadata, %{}), caller_audit_metadata(opts)),
      redacted_diff: Keyword.get(extra, :redacted_diff, %{})
    }
  end

  # Caller facts stamped on every row, e.g. `TeamWorkspaceAdminAuth.audit_opts/1`.
  defp caller_audit_metadata(opts) do
    case Keyword.get(opts, :audit_metadata) do
      %{} = metadata -> metadata
      _ -> %{}
    end
  end

  defp member_metadata(user_id, old_role, new_role) do
    %{
      "target_user_id" => user_id,
      "previous_role" => old_role,
      "new_role" => new_role
    }
  end

  defp role_diff(old_role, new_role) do
    %{"role" => %{"from" => old_role, "to" => new_role}}
  end

  defp member_attempt_metadata(%Project{} = project, target_user_id, reason, extra) do
    %{
      "project_id" => project.id,
      "project_name" => project.name,
      "target_user_id" => target_user_id,
      "reason_class" => failure_reason_class(reason),
      "validation_fields" => validation_fields(reason)
    }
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

  defp compact_metadata(metadata) do
    metadata
    |> Enum.reject(fn {_key, value} -> value in [nil, [], %{}] end)
    |> Map.new()
  end

  defp member_resource_label("project_member", nil), do: "Agent Swarm member write attempt"

  defp member_resource_label("project_member", user_id),
    do: "Agent Swarm member #{short_id(user_id)}"

  defp member_resource_label(_resource_type, user_id), do: "Org member #{short_id(user_id)}"

  defp audit_enabled?(opts) do
    Keyword.get(opts, :audit, false) ||
      present?(Keyword.get(opts, :actor_user_id)) ||
      present?(Keyword.get(opts, :actor_label))
  end

  defp short_id(value) when is_binary(value), do: String.slice(value, 0, 8)
  defp short_id(value), do: value

  defp default_project_min_role(:write), do: "admin"
  defp default_project_min_role(:manage), do: "admin"
  defp default_project_min_role(_), do: "user"

  defp check_org(org_id, user_id, min_role) do
    with {:ok, role} <- org_role(org_id, user_id),
         true <- @org_rank[role] >= @org_rank[min_role] do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp check_project(project_id, user_id, min_role) do
    with {:ok, role} <- project_role(project_id, user_id),
         role_rank when is_integer(role_rank) <- @project_rank[role],
         min_rank when is_integer(min_rank) <- @project_rank[min_role],
         true <- role_rank >= min_rank do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp max_project_role(nil, b), do: b

  defp max_project_role(a, b) do
    if @project_rank[a] >= @project_rank[b], do: a, else: b
  end
end
