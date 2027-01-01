defmodule BridgeForTeams.DreamingDistillation do
  @moduledoc """
  Offline Dreaming distillation of an Organization: on a schedule, or when an
  owner asks once, a Task in the `"cxo"` Agent Swarm reads one time window
  of the Organization's work through the CXO global read (`cxo.list_tasks`,
  `cxo.read_task`) and proposes Skills with `dreaming.propose_skill`. Every
  proposal is a pending `BridgeForTeams.DreamingSkillProposals` row that
  waits for an owner's decision. Nothing here approves or delivers a Skill.

  ## The schedule (`BridgeForTeams.Schema.DreamingSchedule`)

  One row per Organization, off by default. Only a live `owner` reads it,
  turns it on or off, sets its period (`"daily"` or `"weekly"`) or starts one
  window now (`get/2`, `update/4`, `trigger/3`). Anyone else gets
  `:org_owner_required`, which the Dashboard answers with the non-member 404,
  and a `denied` audit row. Turning it on needs an active `"cxo"` Swarm and
  the CXO global read on; the owner who turns it on is the one it runs as.

  ## A run (`BridgeForTeams.Schema.DreamingRun`)

  `BridgeForTeams.DreamingDistillation.Worker` takes due schedules a few at a
  time (`run_due/1`). Before anything is read, each run checks, live and
  under row locks: the Organization is active, its `"cxo"` Swarm is active,
  the CXO global read is on, and the schedule's owner is still an active
  `owner`. When a check fails the run is `"skipped"` with its reason, the
  schedule turns itself off (`paused_reason`), an audit row is written, and
  no Task is made, so nothing is read.

  The window is `[since, until)`, whole seconds. `since` is the schedule's
  cursor (`last_window_until_at`), and never earlier than
  `cxo_global_read_enabled_at`: nothing from before the CXO global read was
  turned on is asked for. Turning the schedule on sets the cursor to that
  time, so the time it was off is not distilled. Without a cursor (a manual
  window of a schedule never turned on) `since` is one period before now. A
  scheduled window is one period long and runs once it has ended; a manual
  window ends now at the latest.
  `[since, until)` is unique per Organization, so a window makes one Task:
  the Task create carries `client_request_id` `"cxo-dreaming:<run id>"`, and
  a retry of the same window reuses its run. The cursor moves forward only
  when a Task was made, and never back (`GREATEST`). The Task is run by the
  `"cxo"` Group's read-only Dreaming Worker (`SalixAgent.CxoDreamingPolicy`),
  never by its Task agent.

  ## The run's authority

  The Task's turns carry no supervisor request, so the Dreaming Worker's
  `cxo.*` and `dreaming.*` calls ask this module (`authorize_read/1`,
  `propose/1`). Salix asks only for a round of that Worker (role `worker`,
  purpose `cxo_dreaming_worker`); any other round, the Router's included,
  must come from a supervisor. Here the call's sealed Task conversation must
  be the conversation of a `"started"` run of the
  Organization of that `"cxo"` Group whose `expires_at` has not passed, and
  the live checks above must hold. A listing must stay inside the run's
  window. A run reads at most 60 pages or Tasks and makes at most 5
  proposals. Its proposals are created as its owner, with
  `source_window_key` `"org_dreaming:<since>..<until>:<skill_name>"`, so a
  run that proposes the same Skill again makes no second proposal.

  A Router turn of the `"cxo"` Swarm that a supervisor asked for may also
  propose (`propose/1` with `"principals"`): the supervisor must resolve to
  one active owner of the Organization on that connect.
  """

  require Logger

  import Ecto.Query

  alias BridgeForTeams.{DreamingSkillProposals, Memberships, Observability, Repo}
  alias BridgeForTeams.Salix.Client

  alias BridgeForTeams.Schema.{
    DreamingRun,
    DreamingSchedule,
    Organization,
    OrgMembership,
    Project,
    User
  }

  @periods %{"daily" => 86_400, "weekly" => 7 * 86_400}
  # How long a started run keeps its authority: room for one Task's work.
  @run_ttl 2 * 3_600
  @max_read_calls 60
  @max_proposals 5
  # A window whose Task could not be made is tried again after this.
  @retry_after 300
  # A `"claimed"` run older than this lost its process and is taken again.
  @claim_stale 600
  @default_batch 5
  @recent_runs 20
  @max_owner_lookups 20

  @type error ::
          :org_owner_required
          | :invalid_period
          | :invalid_enabled
          | :cxo_swarm_required
          | :cxo_global_read_required
          | :nothing_to_distill
          | :run_in_progress

  @doc "The read budget of one run: list pages, Task reads and searches."
  @spec max_read_calls() :: pos_integer()
  def max_read_calls, do: @max_read_calls

  # ---------------------------------------------------------------------------
  # Owner API
  # ---------------------------------------------------------------------------

  @doc "The schedule, its cursor and the latest runs. Owners only."
  @spec get(Organization.t(), term()) :: {:ok, map()} | {:error, :org_owner_required}
  def get(%Organization{} = org, user_id) do
    case live_owner(org.id, user_id, false) do
      {:ok, _user} ->
        {:ok, view(org.id)}

      {:error, :org_owner_required} = error ->
        denied(org, user_id, "read", [])
        error
    end
  end

  @doc """
  Turn the schedule on or off or change its period, as `user_id`. `attrs`:
  `"enabled"` (boolean) and `"period"` (`"daily"` or `"weekly"`), both
  optional. Turning it on needs an active `"cxo"` Swarm and the CXO global
  read on, and makes `user_id` the owner it runs as. Options: `:request_id`.
  """
  @spec update(Organization.t(), term(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def update(%Organization{} = org, user_id, attrs, opts \\ []) when is_map(attrs) do
    result =
      Repo.transaction(fn ->
        with {:ok, user} <- live_owner(org.id, user_id, true),
             {:ok, changes} <- changes(attrs),
             current = lock_schedule!(org.id),
             {:ok, enabled_at} <- enable_allowed(org.id, current, changes),
             {:ok, updated} <- write_schedule(current, user, changes, enabled_at) do
          audit(org.id, user, "dreaming_schedule.updated", "dreaming_schedule", org.id, opts, %{
            "enabled" => updated.enabled,
            "period" => updated.period
          })

          updated
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, _schedule} ->
        {:ok, view(org.id)}

      {:error, :org_owner_required} = error ->
        denied(org, user_id, "update", opts)
        error

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Start one window now, as `user_id`, whether or not the schedule is on: the
  window from the cursor to now. Options: `:request_id`.
  """
  @spec trigger(Organization.t(), term(), keyword()) :: {:ok, map()} | {:error, error()}
  def trigger(%Organization{} = org, user_id, opts \\ []) do
    case live_owner(org.id, user_id, false) do
      {:ok, %User{id: user_id}} ->
        case start_run(org.id, "manual", user_id, opts) do
          {:ok, run} ->
            {:ok, %{"run" => run_dto(run), "schedule" => schedule_dto(get_schedule(org.id))}}

          {:skipped, :org_owner_required} ->
            denied(org, user_id, "trigger", opts)
            {:error, :org_owner_required}

          {:skipped, reason} ->
            {:error, reason}

          {:error, _reason} = error ->
            error
        end

      {:error, :org_owner_required} = error ->
        denied(org, user_id, "trigger", opts)
        error
    end
  end

  # ---------------------------------------------------------------------------
  # Scheduler
  # ---------------------------------------------------------------------------

  @doc """
  Start the windows of at most `opts[:batch]` due schedules (default
  #{@default_batch}). One schedule's failure does not stop the others.
  """
  @spec run_due(keyword()) :: {:ok, non_neg_integer()}
  def run_due(opts \\ []) do
    now = now()

    due =
      from(s in DreamingSchedule,
        where: s.enabled and not is_nil(s.next_run_at) and s.next_run_at <= ^now,
        order_by: [asc: s.next_run_at],
        limit: ^Keyword.get(opts, :batch, @default_batch),
        select: {s.org_id, s.owner_user_id}
      )
      |> Repo.all()

    Enum.each(due, fn {org_id, owner_id} ->
      try do
        start_run(org_id, "schedule", owner_id, [])
      rescue
        exception ->
          Logger.error("bridge_for_teams.dreaming.run_crashed #{Exception.message(exception)}")
      end
    end)

    {:ok, length(due)}
  end

  # One window: live checks and the claim in one transaction, then the Task,
  # then the cursor. Nothing reaches Salix before the checks pass.
  defp start_run(org_id, trigger, actor_id, opts) do
    claim =
      Repo.transaction(fn ->
        schedule = lock_schedule!(org_id)

        if trigger == "schedule" and not due?(schedule) do
          {:not_due, schedule}
        else
          actor_id = if trigger == "schedule", do: schedule.owner_user_id, else: actor_id

          case authority(org_id, actor_id, true) do
            {:ok, org, cxo, user} -> claim_window(org, cxo, user, schedule, trigger)
            {:error, reason} -> skip(org_id, schedule, trigger, actor_id, reason)
          end
        end
      end)

    case claim do
      {:ok, {:claimed, run, org, cxo, user}} ->
        create_task(run, org, cxo, user, opts)

      {:ok, {:existing, run}} ->
        {:ok, run}

      {:ok, {:skipped, reason}} ->
        {:skipped, reason}

      {:ok, {:not_due, _schedule}} ->
        {:skipped, :not_due}

      {:ok, :nothing_to_distill} ->
        {:error, :nothing_to_distill}

      {:error, _reason} = error ->
        error
    end
  end

  defp due?(%DreamingSchedule{enabled: true, next_run_at: %DateTime{} = at}),
    do: DateTime.compare(at, now()) != :gt

  defp due?(_schedule), do: false

  # A refused run reads nothing. A scheduled one also turns the schedule off.
  defp skip(_org_id, _schedule, "manual", _actor_id, :org_owner_required),
    do: {:skipped, :org_owner_required}

  defp skip(_org_id, _schedule, "manual", _actor_id, reason), do: {:skipped, reason}

  defp skip(org_id, schedule, "schedule", actor_id, reason) do
    run =
      Repo.insert!(%DreamingRun{
        org_id: org_id,
        trigger: "schedule",
        actor_user_id: actor_id,
        status: "skipped",
        reason: Atom.to_string(reason)
      })

    {1, _} =
      from(s in DreamingSchedule, where: s.org_id == ^schedule.org_id)
      |> Repo.update_all(
        set: [
          enabled: false,
          paused_reason: Atom.to_string(reason),
          next_run_at: nil,
          updated_at: now_usec()
        ]
      )

    system_audit(org_id, "dreaming_run.skipped", run.id, %{"reason" => Atom.to_string(reason)})
    {:skipped, reason}
  end

  defp claim_window(org, cxo, user, schedule, trigger) do
    case window(org, schedule, trigger) do
      {:ok, since, until} ->
        insert_run(org, cxo, user, schedule, trigger, since, until)

      {:wait, until} ->
        if trigger == "schedule", do: put_next_run(schedule, until)
        :nothing_to_distill
    end
  end

  # `since`: the cursor, or one period before `until` the first time; never
  # before the CXO global read was turned on. A scheduled window is one
  # period and must have ended; a manual one ends now.
  defp window(org, schedule, trigger) do
    now = second(now())
    period = Map.fetch!(@periods, schedule.period)
    floor = ceil_second(org.cxo_global_read_enabled_at)

    since =
      case schedule.last_window_until_at do
        %DateTime{} = cursor -> second(cursor)
        nil -> DateTime.add(now, -period)
      end
      |> later(floor)

    until =
      case trigger do
        "schedule" -> DateTime.add(since, period)
        "manual" -> earlier(DateTime.add(since, period), now)
      end

    cond do
      DateTime.compare(until, since) != :gt -> {:wait, DateTime.add(since, period)}
      DateTime.compare(until, now) == :gt -> {:wait, until}
      true -> {:ok, since, until}
    end
  end

  defp insert_run(org, cxo, user, schedule, trigger, since, until) do
    now = now_usec()

    {count, rows} =
      Repo.insert_all(
        DreamingRun,
        [
          %{
            id: SystemsRuntime.Proc.uuid(),
            org_id: org.id,
            trigger: trigger,
            actor_user_id: user.id,
            status: "claimed",
            window_since: since,
            window_until: until,
            read_calls: 0,
            proposals: 0,
            created_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing,
        conflict_target:
          {:unsafe_fragment,
           "(org_id, window_since, window_until) WHERE window_since IS NOT NULL"},
        returning: true
      )

    # Hold the schedule off the worker while its Task is made.
    if trigger == "schedule", do: put_next_run(schedule, DateTime.add(now, @retry_after))

    case {count, rows} do
      {1, [run]} ->
        {:claimed, run, org, cxo, user}

      {0, _} ->
        existing =
          Repo.one!(
            from(r in DreamingRun,
              where:
                r.org_id == ^org.id and r.window_since == ^since and r.window_until == ^until,
              lock: "FOR UPDATE"
            )
          )

        if retryable?(existing) do
          {1, [run]} =
            from(r in DreamingRun, where: r.id == ^existing.id, select: r)
            |> Repo.update_all(
              set: [status: "claimed", reason: nil, actor_user_id: user.id, updated_at: now]
            )

          {:claimed, run, org, cxo, user}
        else
          {:existing, existing}
        end
    end
  end

  defp retryable?(%DreamingRun{status: "failed"}), do: true

  defp retryable?(%DreamingRun{status: "claimed", updated_at: at}),
    do: DateTime.diff(now(), at) >= @claim_stale

  defp retryable?(_run), do: false

  defp create_task(run, org, cxo, user, opts) do
    outcome =
      with :ok <- billing_open(org),
           {:ok, router_id} <- router(cxo) do
        # The Group's read-only Dreaming Worker runs it, never its Task agent.
        Client.call_optional(:create_cxo_dreaming_task_conversation, [
          cxo.salix_group_id,
          router_id,
          %{
            "title" => "Dreaming distillation " <> window_label(run),
            "content" => prompt(run)
          },
          %{run_id: run.id}
        ])
      end

    case outcome do
      {:ok, %{"conversation_id" => conversation_id}}
      when is_binary(conversation_id) and conversation_id != "" ->
        started(run, org, user, conversation_id, opts)

      other ->
        failed(run, other)
    end
  end

  defp started(run, org, user, conversation_id, opts) do
    {:ok, run} =
      Repo.transaction(fn ->
        now = now_usec()

        {1, [run]} =
          from(r in DreamingRun, where: r.id == ^run.id, select: r)
          |> Repo.update_all(
            set: [
              status: "started",
              conversation_id: conversation_id,
              expires_at: DateTime.add(now, @run_ttl),
              updated_at: now
            ]
          )

        schedule = lock_schedule!(org.id)

        {1, _} =
          from(s in DreamingSchedule, where: s.org_id == ^org.id)
          |> Repo.update_all(
            set: [
              last_window_until_at:
                dynamic_greatest(schedule.last_window_until_at, run.window_until),
              next_run_at:
                if(schedule.enabled,
                  do: DateTime.add(run.window_until, Map.fetch!(@periods, schedule.period))
                ),
              updated_at: now
            ]
          )

        audit(org.id, user, "dreaming_run.started", "dreaming_run", run.id, opts, %{
          "trigger" => run.trigger
        })

        run
      end)

    {:ok, run}
  end

  defp dynamic_greatest(nil, until), do: until

  defp dynamic_greatest(%DateTime{} = cursor, until),
    do: if(DateTime.compare(cursor, until) == :gt, do: cursor, else: until)

  defp failed(run, outcome) do
    Logger.warning("bridge_for_teams.dreaming.task_not_created", reason: inspect(outcome))
    reason = failure_reason(outcome)

    from(r in DreamingRun, where: r.id == ^run.id and r.status == "claimed")
    |> Repo.update_all(set: [status: "failed", reason: reason, updated_at: now_usec()])

    if run.trigger == "schedule" do
      from(s in DreamingSchedule, where: s.org_id == ^run.org_id and s.enabled)
      |> Repo.update_all(set: [next_run_at: DateTime.add(now(), @retry_after)])
    end

    {:error, :task_not_created}
  end

  defp failure_reason({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_reason(_outcome), do: "task_create_failed"

  defp billing_open(%Organization{billing_account_id: account}) when is_binary(account) do
    case BillingCore.TeamsAccess.check(account) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp billing_open(_org), do: {:error, :billing_account_not_found}

  defp router(%Project{salix_group_id: group_id}) do
    with {:ok, group} <- Client.impl().get_group(group_id),
         router when is_binary(router) and router != "" <- group["router_agent_id"],
         true <- SalixStore.Ids.valid_agent_id_for_group?(router, group_id) do
      {:ok, router}
    else
      {:error, _} = error -> error
      _ -> {:error, :router_not_configured}
    end
  end

  defp prompt(run) do
    since = iso(run.window_since)
    until = iso(run.window_until)

    """
    Offline Dreaming distillation for the window [#{since}, #{until}).

    1. List the Tasks of this window with `cxo.list_tasks`, `since` = "#{since}" and `until` = "#{until}". Use `next_cursor` for more pages.
    2. Read the Tasks that look most useful with `cxo.read_task`. This run may make at most #{@max_read_calls} list and read calls in total.
    3. Find repeated work that a reusable Skill would make faster or more reliable for one or more Agent Swarms.
    4. For each such Skill, call `dreaming.propose_skill` once (at most #{@max_proposals} per run). `evidence_refs` holds only opaque ids (`conversation_id`, `group_id`, `message_id`) and `occurred_at` times from the tools, never a summary, a quote or words joined by hyphens.

    A proposal waits for an owner's decision. Do not tell anyone a Skill was delivered.
    """
  end

  defp window_label(run), do: iso(run.window_since) <> ".." <> iso(run.window_until)

  @doc "The `source_window_key` of a run's proposal for `skill_name`."
  @spec source_window_key(DreamingRun.t(), String.t()) :: String.t()
  def source_window_key(%DreamingRun{} = run, skill_name),
    do: "org_dreaming:" <> window_label(run) <> ":" <> skill_name

  # ---------------------------------------------------------------------------
  # The Task's authority (`Salix.Bindings.CxoDreaming`)
  # ---------------------------------------------------------------------------

  @doc """
  Admit one CXO global read call of a distillation Task. `request`:
  `"tenant_id"`, `"group_id"` (the `"cxo"` Group), `"conversation_id"` (the
  sealed Task conversation of the call), `"tool"`, and for `cxo.list_tasks`
  `"since"` and `"until"`. Counts the call against the run's budget.
  `{:ok, %{"since" => since, "until" => until}}` (the run's window) or
  `{:error, reason}`.
  """
  @spec authorize_read(map()) :: {:ok, map()} | {:error, atom()}
  def authorize_read(%{} = request) do
    with {:ok, run, _org, _user} <- active_run(request),
         :ok <- inside_window(run, request),
         :ok <- spend(run, :read_calls, @max_read_calls) do
      {:ok, %{"since" => iso(run.window_since), "until" => iso(run.window_until)}}
    end
  end

  def authorize_read(_request), do: {:error, :not_a_dreaming_run}

  defp inside_window(run, %{"tool" => "cxo.list_tasks"} = request) do
    with {:ok, since} <- parse_time(request["since"]),
         {:ok, until} <- parse_time(request["until"]),
         true <- DateTime.compare(since, run.window_since) != :lt,
         true <- DateTime.compare(until, run.window_until) != :gt do
      :ok
    else
      _ -> {:error, :outside_window}
    end
  end

  defp inside_window(_run, %{"tool" => "cxo.read_task"}), do: :ok
  defp inside_window(_run, _request), do: {:error, :tool_not_allowed}

  @doc """
  Create a pending proposal for a `dreaming.propose_skill` call. `request`:
  `"tenant_id"`, `"group_id"`, `"conversation_id"` (sealed, may be nil),
  `"principals"` (`[%{"connect_id", "open_id"}]`, the supervisors who asked),
  and the proposal fields (`"skill_name"`, `"skill_description"`,
  `"skill_body"`, `"target_project_ids"`, `"evidence_refs"`).

  A call from a started run is made as the run's owner, with the run's
  `source_window_key`; any other call as the one owner the principals name.
  `{:ok, %{"proposal_id", "status", "created", "source_window_key"}}` or
  `{:error, reason}`.
  """
  @spec propose(map()) :: {:ok, map()} | {:error, term()}
  def propose(%{} = request) do
    with {:ok, org, user, run} <- proposer(request),
         :ok <- if(run, do: spend(run, :proposals, @max_proposals), else: :ok) do
      skill_name = request["skill_name"]

      attrs =
        request
        |> Map.take(~w(skill_name skill_description skill_body target_project_ids evidence_refs))
        |> then(fn attrs ->
          if run && is_binary(skill_name),
            do:
              Map.put(attrs, "source_window_key", source_window_key(run, String.trim(skill_name))),
            else: attrs
        end)

      via = if run, do: "cxo_dreaming_run", else: "cxo_agent"

      result = DreamingSkillProposals.create(org, user.id, attrs, via: via)

      # Only a new proposal counts against the run's budget.
      if run && not match?({:ok, _proposal, :created}, result), do: refund(run, :proposals)

      case result do
        {:ok, proposal, created} ->
          {:ok,
           %{
             "proposal_id" => proposal["id"],
             "status" => proposal["status"],
             "created" => created == :created,
             "source_window_key" => proposal["source_window_key"]
           }}

        {:error, _reason} = error ->
          error
      end
    end
  end

  def propose(_request), do: {:error, :org_owner_required}

  @doc """
  The Organization's proposals for a `dreaming.list_proposals` call, without
  Skill text or evidence. `request` as for `propose/1`, plus optional
  `"status"` and `"limit"`.
  """
  @spec list_proposals(map()) :: {:ok, map()} | {:error, term()}
  def list_proposals(%{} = request) do
    with {:ok, org, user, _run} <- proposer(request),
         {:ok, page} <-
           DreamingSkillProposals.list(org, user.id, Map.take(request, ~w(status limit))) do
      {:ok,
       %{
         "proposals" =>
           Enum.map(page["proposals"], fn proposal ->
             %{
               "proposal_id" => proposal["id"],
               "status" => proposal["status"],
               "skill_name" => proposal["skill_name"],
               "skill_description" => proposal["skill_description"],
               "targets" => Enum.map(proposal["targets"], & &1["name"]),
               "source_window_key" => proposal["source_window_key"],
               "created_at" => proposal["created_at"]
             }
           end)
       }}
    end
  end

  def list_proposals(_request), do: {:error, :org_owner_required}

  # A started run's Task proposes as the run's owner; anyone else must be
  # one live owner named by the supervisors who asked.
  defp proposer(request) do
    case active_run(request) do
      {:ok, run, org, user} ->
        {:ok, org, user, run}

      {:error, :not_a_dreaming_run} ->
        with {:ok, org, cxo} <- cxo_org(request["tenant_id"], request["group_id"]),
             {:ok, user} <- owner_of_principals(org, cxo, request["principals"]) do
          {:ok, org, user, nil}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp active_run(request) do
    with {:ok, org, cxo} <- cxo_org(request["tenant_id"], request["group_id"]),
         conversation_id when is_binary(conversation_id) and conversation_id != "" <-
           request["conversation_id"],
         %DreamingRun{} = run <-
           Repo.one(
             from(r in DreamingRun,
               where: r.org_id == ^org.id and r.conversation_id == ^conversation_id,
               order_by: [desc: r.created_at],
               limit: 1
             )
           ) do
      cond do
        run.status != "started" or DateTime.compare(run.expires_at, now()) != :gt ->
          {:error, :run_expired}

        true ->
          case authority(org.id, run.actor_user_id, false) do
            {:ok, org, %Project{id: cxo_id}, user} when cxo_id == cxo.id ->
              {:ok, run, org, user}

            {:ok, _org, _other_cxo, _user} ->
              {:error, :run_expired}

            {:error, reason} ->
              # The run's authority is gone for good: end it now.
              end_run(run)
              {:error, reason}
          end
      end
    else
      {:error, _reason} = error -> error
      _ -> {:error, :not_a_dreaming_run}
    end
  end

  defp end_run(run) do
    from(r in DreamingRun, where: r.id == ^run.id)
    |> Repo.update_all(set: [expires_at: now(), updated_at: now_usec()])
  end

  defp spend(run, field, cap) do
    {count, _} =
      from(r in DreamingRun,
        where:
          r.id == ^run.id and r.status == "started" and r.expires_at > ^now() and
            field(r, ^field) < ^cap
      )
      |> Repo.update_all(inc: [{field, 1}], set: [updated_at: now_usec()])

    if count == 1, do: :ok, else: {:error, budget_error(field)}
  end

  defp refund(run, field) do
    from(r in DreamingRun, where: r.id == ^run.id and field(r, ^field) > 0)
    |> Repo.update_all(inc: [{field, -1}])
  end

  defp budget_error(:read_calls), do: :read_budget_exhausted
  defp budget_error(:proposals), do: :proposal_budget_exhausted

  # The Organization whose active `"cxo"` Project is this Group of this tenant.
  defp cxo_org(tenant_id, group_id) when is_binary(tenant_id) and is_binary(group_id) do
    case Repo.one(
           from(p in Project,
             join: o in Organization,
             on: o.id == p.org_id,
             where:
               p.salix_group_id == ^group_id and p.kind == "cxo" and is_nil(p.archived_at) and
                 o.salix_tenant_id == ^tenant_id and o.status == "active",
             select: {o, p}
           )
         ) do
      {org, cxo} -> {:ok, org, cxo}
      nil -> {:error, :not_a_cxo_swarm}
    end
  end

  defp cxo_org(_tenant_id, _group_id), do: {:error, :not_a_cxo_swarm}

  # Every principal must name the same live owner on its connect. An owner's
  # open_id is found from their email on that connect (at most
  # #{@max_owner_lookups} owners are asked).
  defp owner_of_principals(org, cxo, principals) when is_list(principals) and principals != [] do
    owners = active_owners(org.id)

    matches =
      Enum.map(principals, fn
        %{"connect_id" => connect_id, "open_id" => open_id}
        when is_binary(connect_id) and is_binary(open_id) ->
          Enum.filter(owners, fn {_user_id, email} ->
            open_id in open_ids(org.salix_tenant_id, cxo.salix_group_id, connect_id, email)
          end)

        _other ->
          []
      end)

    case matches |> List.flatten() |> Enum.uniq() do
      [{user_id, _email}] ->
        if Enum.all?(matches, &(&1 != [])),
          do: live_owner(org.id, user_id, false),
          else: {:error, :org_owner_required}

      _none_or_many ->
        {:error, :org_owner_required}
    end
  end

  defp owner_of_principals(_org, _cxo, _principals), do: {:error, :org_owner_required}

  defp active_owners(org_id) do
    from(m in OrgMembership,
      join: u in User,
      on: u.id == m.user_id,
      where: m.org_id == ^org_id and m.role == "owner" and u.status == "active",
      order_by: [asc: u.id],
      limit: @max_owner_lookups,
      select: {u.id, u.email}
    )
    |> Repo.all()
    |> Enum.flat_map(fn
      {id, email} when is_binary(email) -> [{id, email |> String.trim() |> String.downcase()}]
      _no_email -> []
    end)
  end

  defp open_ids(tenant_id, group_id, connect_id, email) do
    case Client.call_optional(:data_policy_people, [tenant_id, group_id, connect_id, email]) do
      {:ok, people} when is_list(people) ->
        for %{"id" => "ou_" <> _ = open_id} <- people, do: open_id

      _unresolved ->
        []
    end
  end

  # ---------------------------------------------------------------------------
  # Live checks
  # ---------------------------------------------------------------------------

  # The Organization is active, its `"cxo"` Swarm is active, the CXO global
  # read is on, and `user_id` is an active owner now. `lock?` holds the
  # organization and membership rows `FOR SHARE`, so turning the CXO global
  # read off or a demotion waits for the claim or wins before it.
  defp authority(org_id, user_id, lock?) do
    org_query =
      from(o in Organization, where: o.id == ^org_id)
      |> then(&if(lock?, do: lock(&1, "FOR SHARE"), else: &1))

    with {:ok, org} <- active_org(Repo.one(org_query)),
         {:ok, user} <- live_owner(org_id, user_id, lock?),
         {:ok, cxo} <- active_cxo(org_id),
         :ok <- global_read_on(org) do
      {:ok, org, cxo, user}
    end
  end

  defp active_org(%Organization{status: "active"} = org), do: {:ok, org}
  defp active_org(_org), do: {:error, :org_inactive}

  defp global_read_on(%Organization{cxo_global_read_enabled_at: %DateTime{}}), do: :ok
  defp global_read_on(_org), do: {:error, :cxo_global_read_off}

  defp active_cxo(org_id) do
    case Repo.one(
           from(p in Project,
             where: p.org_id == ^org_id and p.kind == "cxo" and is_nil(p.archived_at)
           )
         ) do
      %Project{salix_group_id: group_id} = cxo when is_binary(group_id) and group_id != "" ->
        {:ok, cxo}

      _none ->
        {:error, :cxo_swarm_missing}
    end
  end

  defp live_owner(org_id, user_id, lock?) do
    with {:ok, user_id} <- cast_id(user_id) do
      from(m in OrgMembership,
        join: u in User,
        on: u.id == m.user_id,
        join: o in Organization,
        on: o.id == m.org_id,
        where:
          m.org_id == ^org_id and m.user_id == ^user_id and m.role == "owner" and
            u.status == "active" and o.status == "active",
        select: u
      )
      |> then(&if(lock?, do: lock(&1, "FOR SHARE"), else: &1))
      |> Repo.one()
      |> case do
        %User{} = user -> {:ok, user}
        nil -> {:error, :org_owner_required}
      end
    else
      :error -> {:error, :org_owner_required}
    end
  end

  # ---------------------------------------------------------------------------
  # Schedule rows
  # ---------------------------------------------------------------------------

  defp changes(attrs) do
    with {:ok, enabled} <- enabled_change(Map.get(attrs, "enabled", :keep)),
         {:ok, period} <- period_change(Map.get(attrs, "period", :keep)) do
      {:ok, %{enabled: enabled, period: period}}
    end
  end

  defp enabled_change(:keep), do: {:ok, :keep}
  defp enabled_change(value) when is_boolean(value), do: {:ok, value}
  defp enabled_change(_value), do: {:error, :invalid_enabled}

  defp period_change(:keep), do: {:ok, :keep}
  defp period_change(value) when is_map_key(@periods, value), do: {:ok, value}
  defp period_change(_value), do: {:error, :invalid_period}

  defp enable_allowed(org_id, %DreamingSchedule{enabled: false}, %{enabled: true}) do
    with {:ok, _cxo} <- active_cxo(org_id) |> required(:cxo_swarm_required),
         %Organization{cxo_global_read_enabled_at: %DateTime{} = enabled_at} <-
           Repo.one(from(o in Organization, where: o.id == ^org_id, lock: "FOR SHARE")) do
      {:ok, enabled_at}
    else
      {:error, _reason} = error -> error
      _off -> {:error, :cxo_global_read_required}
    end
  end

  defp enable_allowed(_org_id, _schedule, _changes), do: {:ok, nil}

  defp required({:ok, _} = ok, _reason), do: ok
  defp required({:error, _}, reason), do: {:error, reason}

  defp write_schedule(current, user, %{enabled: enabled, period: period}, enabled_at) do
    period = if period == :keep, do: current.period, else: period
    enabled = if enabled == :keep, do: current.enabled, else: enabled
    now = now_usec()

    turned_on? = enabled and not current.enabled
    changed_period? = period != current.period

    # Turned on, it starts from now and never earlier than the CXO global read:
    # the time it was off is not distilled, and next_run_at matches the first
    # window end instead of waking up early on a sub-second enabled_at.
    cursor =
      if turned_on?,
        do: later(second(now()), ceil_second(enabled_at)),
        else: current.last_window_until_at

    next_run_at =
      cond do
        not enabled -> nil
        turned_on? or changed_period? or is_nil(current.next_run_at) -> next_run(cursor, period)
        true -> current.next_run_at
      end

    changes = [
      enabled: enabled,
      period: period,
      last_window_until_at: cursor,
      next_run_at: next_run_at,
      owner_user_id: if(turned_on?, do: user.id, else: current.owner_user_id),
      paused_reason: if(turned_on?, do: nil, else: current.paused_reason),
      updated_at: now
    ]

    {1, [updated]} =
      from(s in DreamingSchedule, where: s.org_id == ^current.org_id, select: s)
      |> Repo.update_all(set: changes)

    {:ok, updated}
  end

  # The next window ends one period after the cursor, and not before now.
  defp next_run(%DateTime{} = cursor, period),
    do: later(DateTime.add(cursor, Map.fetch!(@periods, period)), now())

  defp next_run(nil, period), do: DateTime.add(now(), Map.fetch!(@periods, period))

  defp put_next_run(schedule, at) do
    from(s in DreamingSchedule, where: s.org_id == ^schedule.org_id and s.enabled)
    |> Repo.update_all(set: [next_run_at: at, updated_at: now_usec()])
  end

  # The schedule row, made off when the Organization has none, held
  # `FOR UPDATE` until the transaction ends.
  defp lock_schedule!(org_id) do
    now = now_usec()

    Repo.insert_all(
      DreamingSchedule,
      [%{org_id: org_id, enabled: false, period: "daily", created_at: now, updated_at: now}],
      on_conflict: :nothing,
      conflict_target: [:org_id]
    )

    Repo.one!(from(s in DreamingSchedule, where: s.org_id == ^org_id, lock: "FOR UPDATE"))
  end

  defp get_schedule(org_id), do: Repo.get(DreamingSchedule, org_id)

  # ---------------------------------------------------------------------------
  # Views and audit
  # ---------------------------------------------------------------------------

  defp view(org_id) do
    runs =
      from(r in DreamingRun,
        where: r.org_id == ^org_id,
        order_by: [desc: r.created_at, desc: r.id],
        limit: @recent_runs
      )
      |> Repo.all()

    %{"schedule" => schedule_dto(get_schedule(org_id)), "runs" => Enum.map(runs, &run_dto/1)}
  end

  defp schedule_dto(nil),
    do: %{
      "enabled" => false,
      "period" => "daily",
      "owner_user_id" => nil,
      "last_window_until_at" => nil,
      "next_run_at" => nil,
      "paused_reason" => nil
    }

  defp schedule_dto(%DreamingSchedule{} = schedule),
    do: %{
      "enabled" => schedule.enabled,
      "period" => schedule.period,
      "owner_user_id" => schedule.owner_user_id,
      "last_window_until_at" => schedule.last_window_until_at,
      "next_run_at" => schedule.next_run_at,
      "paused_reason" => schedule.paused_reason
    }

  defp run_dto(%DreamingRun{} = run),
    do: %{
      "id" => run.id,
      "trigger" => run.trigger,
      "status" => run.status,
      "reason" => run.reason,
      "window_since" => run.window_since,
      "window_until" => run.window_until,
      "conversation_id" => run.conversation_id,
      "read_calls" => run.read_calls,
      "proposals" => run.proposals,
      "expires_at" => run.expires_at,
      "created_at" => run.created_at
    }

  # Audit rows carry the `"cxo"` Project id, so the audit trail hides them
  # from everyone who cannot see that Swarm.
  defp audit(org_id, user, action, resource_type, resource_id, opts, metadata) do
    _ =
      Observability.record_audit(%{
        org_id: org_id,
        actor_type: "user",
        actor_user_id: user.id,
        actor_label: user.email,
        action: action,
        resource_type: resource_type,
        resource_id: resource_id,
        result: "ok",
        request_id: Keyword.get(opts, :request_id),
        metadata: audit_metadata(org_id, metadata)
      })

    :ok
  end

  defp system_audit(org_id, action, run_id, metadata) do
    _ =
      Observability.record_audit(%{
        org_id: org_id,
        actor_type: "system",
        actor_label: "dreaming_schedule",
        action: action,
        resource_type: "dreaming_run",
        resource_id: run_id,
        result: "ok",
        metadata: audit_metadata(org_id, metadata)
      })

    :ok
  end

  defp denied(org, user_id, action, opts) do
    with {:ok, user_id} <- cast_id(user_id),
         {:ok, _role} <- Memberships.org_role(org.id, user_id) do
      _ =
        Observability.record_write_attempt(%{
          org_id: org.id,
          actor_type: "user",
          actor_user_id: user_id,
          action: "dreaming_schedule." <> action,
          resource_type: "dreaming_schedule",
          resource_id: org.id,
          result: "denied",
          reason: :org_owner_required,
          request_id: Keyword.get(opts, :request_id),
          metadata: audit_metadata(org.id, %{})
        })
    end

    :ok
  end

  defp audit_metadata(org_id, metadata) do
    case active_cxo(org_id) do
      {:ok, cxo} -> Map.put(metadata, "project_id", cxo.id)
      _none -> metadata
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> :error
    end
  end

  defp parse_time(_value), do: :error

  defp iso(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # A whole second, kept at microsecond precision for the `_usec` columns.
  defp second(%DateTime{} = at), do: %{DateTime.truncate(at, :second) | microsecond: {0, 6}}

  defp ceil_second(%DateTime{} = at) do
    floor = second(at)
    if DateTime.compare(floor, at) == :lt, do: DateTime.add(floor, 1), else: floor
  end

  defp later(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)
  defp earlier(a, b), do: if(DateTime.compare(a, b) == :gt, do: b, else: a)

  defp now, do: SystemsClock.utc_now()
  defp now_usec, do: SystemsClock.timestamp(:utc_datetime_usec)

  defp cast_id(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp cast_id(_value), do: :error
end
