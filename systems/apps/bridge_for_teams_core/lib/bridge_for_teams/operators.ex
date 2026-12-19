defmodule BridgeForTeams.Operators do
  @moduledoc """
  AI colleagues ("Operators"): existing `"standard"` Agent Swarms with an
  Operator profile. No new one is made, and their own work and badge read are
  retired.

  Nothing here has its own table or lifecycle. The profile is columns of the
  Swarm's `projects` row (`Project.put_operator/2`, including
  `operator_paused_at`). What stays: pause (`set_paused/4`), archive
  (`after_archive/1`), and schedule retirement (`retire_from_outbox/1`,
  `retire_page/2`, `retire_own_schedule/3`). Each `"bootstrap_operator"`
  outbox row and each page of the release sweep retire the Swarm's fixed
  Router schedules (`own_schedule_ids/1`, ids derived from the Project id by
  `schedule_id/2`), each only where the Swarm's Router owns it.
  """

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Outbox, Repo}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{Agent, Organization, Project, ReconcileOutbox, User}

  @role_templates ~w(customer_support engineering_oncall compute_ops data_ops custom)
  @op "bootstrap_operator"
  @schedule_kinds ~w(beat digest day1 day1_report)
  # Internal one-shot self-onboarding catch-up of an earlier release.
  @internal_schedule_kinds ~w(onboard)
  # Retired probation review of an earlier release.
  @retired_schedule_kinds ~w(probation)
  @verify_after_ms 15 * 60_000

  # Each Salix call of a retirement waits at most this long, and less when a
  # release page has less left (a remote call adds its own 5 s guard).
  @retire_call_ms 5_000
  @retire_page_limit 25

  @doc "The role templates a Project's `operator_role_template` column accepts."
  @spec role_templates() :: [String.t()]
  def role_templates, do: @role_templates

  @doc "The outbox op that retires an Operator's fixed schedules (`BridgeForTeams.Salix.Reconciler`)."
  @spec op() :: String.t()
  def op, do: @op

  @doc "Whether the Swarm is an Operator."
  @spec operator?(Project.t()) :: boolean()
  def operator?(%Project{operator_role_template: template}), do: is_binary(template)

  @doc """
  The Salix schedule id of one Operator schedule (`"beat"`, `"digest"`,
  `"day1"`, `"day1_report"`, the internal `"onboard"` catch-up, or the
  retired `"probation"` review): a valid `sch1_` id derived from the Project id.
  """
  @spec schedule_id(Project.t() | Ecto.UUID.t(), String.t()) :: String.t()
  def schedule_id(%Project{id: id}, kind), do: schedule_id(id, kind)

  def schedule_id(project_id, kind)
      when is_binary(project_id) and
             (kind in @schedule_kinds or kind in @internal_schedule_kinds or
                kind in @retired_schedule_kinds) do
    <<n::unsigned-64, _rest::binary>> =
      :crypto.hash(:sha256, "cft-operator-schedule:" <> kind <> ":" <> project_id)

    "sch1_" <> String.pad_leading(Integer.to_string(rem(n, 10_000_000_000_000_000_000)), 19, "0")
  end

  # ---- Pause ----

  @doc """
  Pause or resume an Operator's work. `operator_paused_at` is written; chat
  intake and group listening read it, so they stop or start once it commits.
  A pause first marks the Group `operator` (the intake checks only marked
  Groups): a failure there is the answer, and nothing is paused. Its
  schedules are retired, so none is paused or resumed. Its Loops are left as
  they are: a person pauses or ends them on the Loops page.
  Pausing a paused Operator, or resuming a working one, changes nothing.
  Swarm `admin` only.
  """
  @spec set_paused(Organization.t(), Project.t(), User.t(), boolean()) ::
          {:ok, map()} | {:error, term()}
  def set_paused(%Organization{} = org, %Project{} = project, %User{} = actor, paused?)
      when is_boolean(paused?) do
    with :ok <- manageable(org, project, actor),
         true <- operator?(project) || {:error, :not_operator},
         # Chat intake asks about the pause only for a Group marked an AI
         # colleague's: a Swarm made an Operator whose first row has not run
         # yet gets the mark first, so a mark that cannot be written changes
         # nothing and is the answer.
         :ok <- if(paused?, do: mark_group_operator(org, project), else: :ok),
         {:ok, _project} <- write_paused(project, paused?) do
      {:ok, %{"paused" => paused?}}
    end
  end

  defp write_paused(project, paused?) do
    now = SystemsClock.utc_now()

    Repo.transaction(fn ->
      query =
        if paused?,
          do:
            from(p in Project,
              where: p.id == ^project.id and is_nil(p.archived_at),
              select: p,
              update: [
                set: [operator_paused_at: fragment("COALESCE(?, ?)", p.operator_paused_at, ^now)]
              ]
            ),
          else:
            from(p in Project,
              where: p.id == ^project.id and is_nil(p.archived_at),
              select: p,
              update: [set: [operator_paused_at: nil]]
            )

      case Repo.update_all(query, []) do
        {1, [updated]} -> updated
        {0, _none} -> Repo.rollback(:not_found)
      end
    end)
  end

  defp manageable(org, project, actor) do
    cond do
      project.org_id != org.id -> {:error, :not_found}
      project.kind != "standard" or not is_nil(project.archived_at) -> {:error, :not_found}
      match?({:ok, "admin"}, Memberships.project_role(project.id, actor.id)) -> :ok
      true -> {:error, :forbidden}
    end
  end

  # ---- Outbox & Retirement ----

  @doc """
  The ids of the Operator's own schedules, the retired probation review
  included (`[]` for another Swarm). Archiving deletes them, so they do not
  block it.
  """
  @spec own_schedule_ids(Project.t()) :: [String.t()]
  def own_schedule_ids(%Project{} = project) do
    if operator?(project),
      do:
        Enum.map(
          @schedule_kinds ++ @internal_schedule_kinds ++ @retired_schedule_kinds,
          &schedule_id(project, &1)
        ),
      else: []
  end

  @doc false
  @spec after_archive(Project.t()) :: :ok
  def after_archive(%Project{} = project) do
    # The caller's struct may predate an upgrade: read the row as it is now.
    if operator?(Repo.get!(Project, project.id)),
      do: enqueue(project, %{"project_id" => project.id, "mode" => "retire"}),
      else: :ok
  end

  defp enqueue(%Project{} = project, payload) do
    # After the Group and Router rows of the same create (`+0..3` µs).
    created_at = DateTime.add(SystemsClock.timestamp(:utc_datetime_usec), 4, :microsecond)

    verify =
      Map.merge(payload, %{
        "verify" => true,
        "not_before_ms" => SystemsClock.system_time(:millisecond) + @verify_after_ms
      })

    # Both rows or neither, also for a caller that holds no transaction.
    Repo.transaction(fn ->
      with {:ok, _row} <-
             Outbox.enqueue("project", project.id, @op, payload, created_at: created_at),
           {:ok, _row} <-
             Outbox.enqueue("project", project.id, @op, verify, created_at: created_at) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Apply one `"bootstrap_operator"` row: the AI colleague's fixed schedules
  are retired. A missing Swarm, or one that is no longer an Operator, is
  skipped. While a live Swarm's Group or Router is still being created the row
  waits (`{:transient, :group_create_pending}`); a live Swarm's Group keeps
  its `operator` mark, for chat intake. Then each of the up to
  #{length(@schedule_kinds ++ @internal_schedule_kinds ++ @retired_schedule_kinds)}
  schedule ids is deleted only when the Swarm's Router owns it
  (`retire_own_schedule/3`).
  """
  @spec retire_from_outbox(map()) :: {:ok, atom()} | {:error, term()}
  def retire_from_outbox(payload) when is_map(payload) do
    with %Project{} = project <- Repo.get(Project, payload["project_id"] || ""),
         true <- operator?(project) do
      router = router(project)
      deadline = SystemsClock.monotonic_time(:millisecond) + 12 * @retire_call_ms

      with :ok <- mark_live(project, router) do
        retire_schedules(project, router, deadline)
      end
    else
      _missing_or_not_operator -> {:ok, :skipped}
    end
  rescue
    Ecto.Query.CastError -> {:ok, :skipped}
  end

  # A live Swarm waits for its Group and Router create rows; with its Router
  # it keeps the Group's mark. An archived one writes no Group.
  defp mark_live(%Project{archived_at: nil} = project, router) do
    with :ok <- provisioned(project, router),
         %Agent{} <- router || :no_router do
      mark_group_operator(Repo.get!(Organization, project.org_id), project)
    else
      :no_router -> :ok
      error -> error
    end
  end

  defp mark_live(_archived, _router), do: :ok

  @doc """
  One page of the release sweep over every AI colleague (active, paused or
  archived), in Project id order after `after_id`: each one's fixed
  schedules are retired as `retire_from_outbox/1` retires them, within
  `remaining_ms` from now. `{:ok, %{processed: n, next: last_done_id | nil}}`;
  a page cut short by the time keeps its place, and one that finishes no
  Project in time is `{:error, :page_budget_exhausted}`, never a last page.
  """
  @spec retire_page(Ecto.UUID.t() | nil, integer()) ::
          {:ok, %{processed: non_neg_integer(), next: Ecto.UUID.t() | nil}} | {:error, term()}
  def retire_page(after_id, remaining_ms) when is_integer(remaining_ms) do
    deadline = SystemsClock.monotonic_time(:millisecond) + remaining_ms

    query =
      from(p in Project,
        where: not is_nil(p.operator_role_template),
        order_by: [asc: p.id],
        limit: @retire_page_limit
      )

    query = if is_nil(after_id), do: query, else: from(p in query, where: p.id > ^after_id)
    projects = if left?(deadline), do: Repo.all(query, db_timeout(deadline)), else: []

    # A page read that ran out of time, even an empty one, is no last page.
    if left?(deadline),
      do: settle_page(retire_each(projects, deadline), length(projects)),
      else: {:error, :page_budget_exhausted}
  end

  defp retire_each(projects, deadline) do
    Enum.reduce_while(projects, {0, nil}, fn project, {done, last} ->
      result =
        with true <- left?(deadline),
             {:ok, _retired} <-
               retire_schedules(project, router(project, db_timeout(deadline)), deadline),
             # A Project counts only when it finished in time.
             true <- left?(deadline) do
          {:ok, :retired}
        else
          false -> {:error, {:transient, :page_budget_exhausted}}
          {:error, _reason} = error -> error
        end

      case result do
        {:ok, _retired} -> {:cont, {done + 1, project.id}}
        {:error, {:transient, _reason}} = error -> {:halt, {done, last, error}}
        {:error, _permanent} = error -> {:halt, {0, nil, error}}
      end
    end)
  end

  defp settle_page({done, last}, @retire_page_limit), do: {:ok, %{processed: done, next: last}}
  defp settle_page({done, _last}, _count), do: {:ok, %{processed: done, next: nil}}

  defp settle_page({0, nil, {:error, {:transient, :page_budget_exhausted}}}, _count),
    do: {:error, :page_budget_exhausted}

  defp settle_page({0, nil, error}, _count), do: error
  defp settle_page({done, last, _stopped}, _count), do: {:ok, %{processed: done, next: last}}

  defp retire_schedules(project, router, deadline) do
    agent_id = router && router.salix_agent_id

    project
    |> own_schedule_ids()
    |> Enum.reduce_while({:ok, :retired}, fn id, acc ->
      case retire_own_schedule(id, agent_id, deadline) do
        :ok -> {:cont, acc}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp left?(deadline), do: deadline > SystemsClock.monotonic_time(:millisecond)

  defp db_timeout(deadline),
    do: [timeout: max(1, deadline - SystemsClock.monotonic_time(:millisecond))]

  # A Salix call that timed out with the page's time gone is the page's
  # budget, not a fault of the schedule.
  defp transient(:timeout, deadline) do
    if left?(deadline),
      do: {:error, {:transient, :timeout}},
      else: {:error, {:transient, :page_budget_exhausted}}
  end

  defp transient(reason, _deadline), do: {:error, {:transient, reason}}

  # What one Salix call may wait, from `deadline` now: what is left, less the
  # 5 s a remote call adds, at most `@retire_call_ms`; nil when that is none.
  defp call_timeout(deadline) do
    timeout = min(@retire_call_ms, deadline - SystemsClock.monotonic_time(:millisecond) - 5_000)
    if timeout > 0, do: timeout
  end

  @doc """
  Retire one fixed schedule of an AI colleague whose Router is `agent_id`,
  each Salix call bounded by what is left of `deadline` (monotonic ms):
  deleted only when that Router owns it (never a Task's, never another
  owner's). With no Router, only its absence is checked. `:ok` when it is
  gone; `{:error, {:transient, reason}}` to retry (the Router's own schedule
  made again meanwhile, or no time left, included);
  `{:error, {:schedule_owner_mismatch, id}}` for a schedule of another
  owner, which stays.
  """
  @spec retire_own_schedule(String.t(), String.t() | nil, integer()) :: :ok | {:error, term()}
  def retire_own_schedule(schedule_id, nil, deadline), do: absent(schedule_id, nil, deadline)

  def retire_own_schedule(schedule_id, agent_id, deadline) do
    with timeout when is_integer(timeout) <- call_timeout(deadline) do
      case Client.impl().delete_agent_owned_schedule(schedule_id, agent_id, timeout: timeout) do
        :ok -> :ok
        {:error, :not_found} -> absent(schedule_id, agent_id, deadline)
        {:error, reason} -> transient(reason, deadline)
      end
    else
      nil -> {:error, {:transient, :page_budget_exhausted}}
    end
  end

  defp absent(schedule_id, agent_id, deadline) do
    with timeout when is_integer(timeout) <- call_timeout(deadline) do
      case Client.impl().get_schedule(schedule_id, timeout: timeout) do
        {:error, :not_found} ->
          :ok

        {:ok, %{"agent_id" => ^agent_id, "receiver" => receiver}}
        when is_binary(agent_id) and receiver in [nil, "agent"] ->
          {:error, {:transient, {:schedule_recreated, schedule_id}}}

        {:ok, _other_owner} ->
          {:error, {:schedule_owner_mismatch, schedule_id}}

        {:error, reason} ->
          transient(reason, deadline)
      end
    else
      nil -> {:error, {:transient, :page_budget_exhausted}}
    end
  end

  # The Group's AI colleague mark, which chat intake reads; its description
  # stays as it is.
  defp mark_group_operator(org, project) do
    case Client.impl().get_group(project.salix_group_id) do
      {:ok, %{"tenant_id" => tenant_id, "operator" => true}}
      when tenant_id == org.salix_tenant_id ->
        :ok

      {:ok, %{"tenant_id" => tenant_id}} when tenant_id == org.salix_tenant_id ->
        case Client.impl().update_group(project.salix_group_id, tenant_id, %{"operator" => true}) do
          {:error, reason} -> {:error, {:transient, reason}}
          _updated -> :ok
        end

      {:ok, _other_tenant} ->
        {:error, :group_tenant_mismatch}

      {:error, reason} ->
        {:error, {:transient, reason}}
    end
  end

  # The Swarm's Group create row, and its Router's when it has one.
  defp provisioned(project, router) do
    router_id = router && router.id

    pending =
      from(r in ReconcileOutbox,
        where:
          r.status == "pending" and
            ((r.aggregate == "project" and r.aggregate_id == ^project.id and
                r.op == "create_group") or
               (r.aggregate == "agent" and r.aggregate_id == ^(router_id || "") and
                  r.op == "create_owned_agent"))
      )
      |> Repo.exists?()

    if pending, do: {:error, {:transient, :group_create_pending}}, else: :ok
  end

  defp router(%Project{id: project_id}, opts \\ []) do
    from(a in Agent,
      where: a.project_id == ^project_id and a.role == "router" and a.slot == "router",
      order_by: [asc: a.created_at],
      limit: 1
    )
    |> Repo.one(opts)
  end
end
