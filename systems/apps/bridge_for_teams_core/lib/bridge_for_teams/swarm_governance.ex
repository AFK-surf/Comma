defmodule BridgeForTeams.SwarmGovernance do
  @moduledoc """
  The organization switch for strict Agent Swarm governance
  (`Organization.strict_swarm_governance`, off by default). With it off,
  nothing changes. With it on, for each `"standard"` Swarm of the
  organization:

    * at most one person holds an explicit `"admin"` grant (the Swarm's lead):
      a second one is refused with `:swarm_lead_exists`
      (`Memberships.put_project_member/4`);
    * an org `admin` who is not an `owner` gets no role on the Swarm from that
      alone (`Memberships.project_role/2`, `visible_projects_query/2`): only an
      org `owner` or a holder of an explicit grant reads or changes its
      settings, name and Data policy;
    * only an org `owner` manages departments, assigns a Swarm's department
      or changes its cross-Swarm search grants (`org_derived_admin?/2`), and
      an org `admin` who is not an `owner` reads only the audit rows of the
      Swarms they hold an explicit grant on (`audit_scope/3`);
    * a new Swarm starts with its memory writes locked
      (`memory_writers.restricted: true`, nobody named);
    * the Salix Group carries `strict_governance: true` (sent by
      `BridgeForTeams.InboundPrincipals`), so that only the lead's Feishu or
      Lark account gets a welcome when it adds the bot to a chat
      (`SalixIM.LarkChatJoin`), only the lead's personal Feishu or Lark sign-in
      is used and only the lead starts one
      (`Salix.Bindings.IMUserAccounts`, `SalixAgent.Tools.OAuth`), and only the
      lead renames a Worker (`SalixAgent.AgentManagement`) or is told the
      Router's name and identity are fixed (`SalixAgent.ToolPolicy`).

  Only an org `owner` turns it on or off (`set/3`). Turning it on is refused
  with `{:multiple_swarm_leads, count}` while some `"standard"` Swarm has more
  than one explicit lead. Each change enqueues a Group sync of every active
  `"standard"` Swarm of the organization in its own transaction.
  """

  import Ecto.Query

  alias BridgeForTeams.{InboundPrincipals, Observability, OrgCommaAccounts, Repo}
  alias BridgeForTeams.Schema.{Organization, OrgMembership, Project, ProjectMembership, User}

  # The providers whose personal accounts Salix uses only from a Swarm's lead.
  @governed_providers ~w(feishu lark)

  @doc "Whether the organization's strict Agent Swarm governance is on."
  @spec strict?(Organization.t() | Ecto.UUID.t() | nil) :: boolean()
  def strict?(%Organization{strict_swarm_governance: strict}), do: strict == true

  def strict?(org_id) when is_binary(org_id) do
    from(o in Organization, where: o.id == ^org_id, select: o.strict_swarm_governance)
    |> Repo.one()
    |> Kernel.==(true)
  end

  def strict?(_org), do: false

  @doc "The switch as the dashboard shows it."
  @spec policy(Organization.t()) :: %{strict_swarm_governance: boolean()}
  def policy(%Organization{} = org), do: %{strict_swarm_governance: strict?(org)}

  @doc """
  Turn the switch on or off as `opts[:actor_user_id]`. Under the organization
  row lock the actor must be an active owner of the active organization, else
  `{:error, :forbidden}`. Turning it on while a `"standard"` Swarm has more
  than one explicit lead who is still an org member is
  `{:error, {:multiple_swarm_leads, swarms}}`, with up to
  50 of those Swarms (`%{id, name}`). A change is audited with the
  values before and after; setting the value it already has writes nothing.
  """
  @spec set(Organization.t(), term(), keyword()) ::
          {:ok, %{strict_swarm_governance: boolean()}}
          | {:error,
             :invalid_policy
             | :forbidden
             | :org_not_found
             | {:multiple_swarm_leads, [%{id: Ecto.UUID.t(), name: String.t()}]}}
  def set(%Organization{} = org, enabled, opts) when is_boolean(enabled) do
    actor_user_id = Keyword.get(opts, :actor_user_id)

    Repo.transaction(fn ->
      with :ok <- OrgCommaAccounts.lock_org(org.id),
           :ok <- owner(org.id, actor_user_id),
           %Organization{} = current <- Repo.get(Organization, org.id),
           before = strict?(current),
           false <- before == enabled,
           :ok <- single_leads(org.id, enabled),
           {:ok, updated} <-
             current
             |> Organization.governance_changeset(%{strict_swarm_governance: enabled})
             |> Repo.update(),
           :ok <- enqueue_org_swarms(org.id),
           {:ok, _audit} <- audit(org, actor_user_id, before, enabled, opts) do
        policy(updated)
      else
        true -> policy(%Organization{strict_swarm_governance: enabled})
        nil -> Repo.rollback(:org_not_found)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def set(%Organization{}, _enabled, _opts), do: {:error, :invalid_policy}

  @doc """
  Under strict governance, whether `user_id` may take an explicit `"admin"`
  grant on the `"standard"` Project: `{:error, :swarm_lead_exists}` while
  someone else who is still an org member holds one (a former member's
  leftover grant leads nothing, as in `BridgeForTeams.InboundPrincipals`). Locks the organization row (shared, against `set/3`)
  and the Project row (against a concurrent grant). Call it inside the
  transaction of the grant. `:ok` for any other Project or organization.
  """
  @spec ensure_single_lead(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | {:error, :swarm_lead_exists}
  def ensure_single_lead(project_id, user_id) do
    strict =
      from(o in Organization,
        join: p in Project,
        on: p.org_id == o.id,
        where: p.id == ^project_id and p.kind == "standard",
        select: o.strict_swarm_governance,
        lock: "FOR SHARE OF o0"
      )
      |> Repo.one()

    if strict == true do
      from(p in Project, where: p.id == ^project_id, select: p.id, lock: "FOR UPDATE")
      |> Repo.one()

      other_lead? =
        project_id
        |> active_leads()
        |> where([m], m.user_id != ^user_id)
        |> Repo.exists?()

      if other_lead?, do: {:error, :swarm_lead_exists}, else: :ok
    else
      :ok
    end
  end

  @doc """
  Under strict governance, whether `user_id` may connect a Feishu or Lark
  account to the `"standard"` Swarm `project` (`ProjectOAuthConnections`):
  only the Swarm's lead (an explicit `"admin"` grant) may. Salix uses only a
  lead's Feishu or Lark connection (`SalixAgent.SwarmGovernance.lead_binding?/2`),
  so a connection by anyone else, an org `owner` included, could never be
  used. `{:error, :swarm_lead_required}` for them; `:ok` for any other
  provider, a `"cxo"` Swarm, or an organization with the switch off.
  """
  @spec ensure_account_connector(Project.t(), Ecto.UUID.t() | nil, String.t()) ::
          :ok | {:error, :swarm_lead_required}
  def ensure_account_connector(%Project{kind: "standard"} = project, user_id, provider)
      when provider in @governed_providers do
    cond do
      not strict?(project.org_id) -> :ok
      lead_grant?(project.id, user_id) -> :ok
      true -> {:error, :swarm_lead_required}
    end
  end

  def ensure_account_connector(_project, _user_id, _provider), do: :ok

  defp lead_grant?(project_id, user_id) when is_binary(user_id) and user_id != "",
    do: match?({:ok, "admin"}, BridgeForTeams.Memberships.project_grant(project_id, user_id))

  defp lead_grant?(_project_id, _user_id), do: false

  @doc """
  Whether an org role alone makes its holder an admin of every `"standard"`
  Swarm of the organization: an `owner` always, an `admin` only while strict
  governance is off.
  """
  @spec org_derived_admin?(Ecto.UUID.t() | Organization.t(), String.t() | nil) :: boolean()
  def org_derived_admin?(_org, "owner"), do: true
  def org_derived_admin?(org, "admin"), do: not strict?(org)
  def org_derived_admin?(_org, _role), do: false

  @doc """
  The `Observability.page_audit_logs/2` scope of an org audit trail read by
  `user_id` with org `role`: rows of a Project kind the role does not see
  stay out (`Memberships.visible_kinds/1`), and unless the role alone makes
  its holder an admin of every Swarm (`org_derived_admin?/2`), so do the rows
  of a Project the reader holds no explicit grant on.
  """
  @spec audit_scope(Ecto.UUID.t() | Organization.t(), Ecto.UUID.t(), String.t() | nil) ::
          keyword()
  def audit_scope(org, user_id, role) do
    kinds = [kinds: BridgeForTeams.Memberships.visible_kinds(role)]

    if org_derived_admin?(org, role),
      do: kinds,
      else: Keyword.put(kinds, :granted_to, user_id)
  end

  @doc """
  Whether a holder of org `role` manages the `"standard"` Swarm `project` on
  an organization-level page (meetings, group coverage, daily brief, station
  members): an `owner` always; an `admin` while strict governance is off, and
  while it is on only with an explicit `"admin"` grant on the Swarm; anyone
  else never (those pages stay org owner/admin pages).
  """
  @spec org_admin_manages?(Project.t(), Ecto.UUID.t(), String.t() | nil) :: boolean()
  def org_admin_manages?(_project, _user_id, "owner"), do: true

  def org_admin_manages?(%Project{} = project, user_id, "admin") do
    not strict?(project.org_id) or
      match?({:ok, "admin"}, BridgeForTeams.Memberships.project_grant(project.id, user_id))
  end

  def org_admin_manages?(_project, _user_id, _role), do: false

  # Explicit `"admin"` grants of people who are still org members.
  defp active_leads(project_id) do
    from(m in ProjectMembership,
      join: p in Project,
      on: p.id == m.project_id,
      join: om in OrgMembership,
      on: om.org_id == p.org_id and om.user_id == m.user_id,
      where: m.project_id == ^project_id and m.role == "admin"
    )
  end

  defp owner(org_id, actor_user_id) when is_binary(actor_user_id) do
    from(m in OrgMembership,
      join: o in Organization,
      on: o.id == m.org_id,
      join: u in User,
      on: u.id == m.user_id,
      where:
        m.org_id == ^org_id and m.user_id == ^actor_user_id and m.role == "owner" and
          o.status == "active" and u.status == "active",
      select: true
    )
    |> Repo.exists?()
    |> if(do: :ok, else: {:error, :forbidden})
  end

  defp owner(_org_id, _actor_user_id), do: {:error, :forbidden}

  defp single_leads(_org_id, false), do: :ok

  @max_listed 50

  defp single_leads(org_id, true) do
    swarms =
      from(m in ProjectMembership,
        join: p in Project,
        on: p.id == m.project_id,
        join: om in OrgMembership,
        on: om.org_id == p.org_id and om.user_id == m.user_id,
        where:
          p.org_id == ^org_id and p.kind == "standard" and is_nil(p.archived_at) and
            m.role == "admin",
        group_by: [p.id, p.name],
        having: count(m.user_id) > 1,
        order_by: [asc: p.name, asc: p.id],
        limit: @max_listed,
        select: %{id: p.id, name: p.name}
      )
      |> Repo.all()

    if swarms == [], do: :ok, else: {:error, {:multiple_swarm_leads, swarms}}
  end

  # Each active `"standard"` Swarm's Group learns the switch from its next
  # inbound principal sync, which also writes its lead.
  defp enqueue_org_swarms(org_id) do
    from(p in Project,
      where: p.org_id == ^org_id and p.kind == "standard" and is_nil(p.archived_at),
      select: p.id
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn project_id, :ok ->
      case InboundPrincipals.enqueue(project_id) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp audit(org, actor_user_id, before, enabled, opts) do
    Observability.record_audit(%{
      org_id: org.id,
      actor_type: if(actor_user_id, do: "user", else: "system"),
      actor_user_id: actor_user_id,
      actor_label: Keyword.get(opts, :actor_label),
      action: "org.swarm_governance.updated",
      resource_type: "organization",
      resource_id: org.id,
      resource_label: org.name,
      result: "ok",
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata: %{
        "before" => %{"strict_swarm_governance" => before},
        "after" => %{"strict_swarm_governance" => enabled}
      }
    })
  end
end
