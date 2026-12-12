defmodule BridgeForTeams.Operators do
  @moduledoc """
  AI colleagues ("Operators"): a `"standard"` Agent Swarm hired for one role,
  with one direct lead and a probation period.

  Nothing here has its own table or lifecycle. The profile is columns of the
  Swarm's `projects` row (`Project.put_operator/2`, with when it was paused
  and when Day 1 started). Everything else is an existing owner,
  converged by `"bootstrap_operator"` outbox rows:

    * the Router's instructions (`system_prompt`), written with the Router on
      create and later through `Agents.update_agent/3`;
    * the lead's explicit `admin` grant (`Memberships.put_project_member/4`);
    * the profile document (`@operator_doc`, product-owned, rewritten when
      it differs) and the plan (`@plan_doc`, written once, then the
      Router's own) in the Router's workspace, and the Router's native
      memory file (`@memory_doc`, made once with a heading, then the
      Router's own; who may change memory is the Data policy page's to
      say). The Router keeps who owns what in `@people_doc` itself;
    * the org plugins picked at hire (`Plugins.enable_project_plugin/4`);
    * up to five Router schedules with ids derived from the Project id
      (`schedule_id/2`): the work beat, the Friday digest, the one-shot
      probation review, and the one-shot Day 1 message to the lead and
      Day 1 plan report.

  `hire/3` creates the Swarm through `Projects.create_project/3` and enqueues
  its rows in the same transaction, after the Group and Router rows. Each
  change commits a sync row and a verify row (`enqueue/2`).
  `bootstrap_from_outbox/1` applies a row and is safe to run again:
  documents and schedules have fixed paths and ids, the Router's own
  documents are never overwritten, and a schedule that exists is left as it
  is. Archiving the Swarm enqueues the same op, which then deletes the five
  schedules.
  """

  import Ecto.Query

  require Logger

  alias BridgeForTeams.{
    Accounts,
    Agents,
    Departments,
    Memberships,
    Observability,
    Outbox,
    Plugins,
    Projects,
    Repo,
    Schedules,
    SwarmGovernance
  }

  alias BridgeForTeams.Operators.{Handover, Reachability}
  alias BridgeForTeams.Salix.Client

  alias BridgeForTeams.Schema.{
    Agent,
    OrgMembership,
    Organization,
    Project,
    ProjectMembership,
    ReconcileOutbox,
    User
  }

  @role_templates ~w(customer_support engineering_oncall compute_ops data_ops custom)
  @role_titles %{
    "customer_support" => "Customer support and feedback",
    "engineering_oncall" => "Engineering on-call and release follow-up",
    "compute_ops" => "Compute cost operations",
    "data_ops" => "Business data and operations review",
    "custom" => "Custom role"
  }
  # Older customer support template default charters that addressed customers
  # directly or restricted work to internal chats, each mapped to its current
  # default: both the full hire form (`templateCharter` in the dashboard, with
  # the style section) and the short form without the style section
  # (`EnableOperatorDialog` when upgrading an existing Swarm). Only an unedited
  # one is shown as the current default; a charter the lead changed is used as
  # written.
  @current_support_short_en "Answer colleagues' questions in the support chats. Collect recurring customer problems and feedback, and summarize them for the team. Red lines: never promise refunds, discounts or delivery dates; hand anything about money or contracts to the lead."
  @current_support_style_en "\n\nHow you work and speak\nAcknowledge the person's concern first, then give the next step. Use plain words, not internal terms. Do not promise what you cannot do or are not sure of. When the same problem comes up a third time, report it to your lead."
  @current_support_short_zh "在客服支持群里帮同事答疑，收集反复出现的客户问题与反馈并整理给团队。红线：绝不承诺退款、折扣或交付日期；涉及钱和合同的事交给主管。"
  @current_support_style_zh "\n\n做事和说话的方式\n先回应对方的着急，再给下一步；用对方听得懂的话，不用内部术语；做不到或不确定的事不答应；同一个问题第三次出现时上报给主管。"
  @old_customer_support_short_en "Answer customer and colleague questions in the support chats. Collect recurring problems and feedback, and summarize them for the team. Red lines: never promise refunds, discounts or delivery dates; hand anything about money or contracts to the lead."
  @old_internal_support_short_en "Answer colleagues' questions in the internal support chats. Collect recurring customer problems and feedback, and summarize them for the team. Red lines: never promise refunds, discounts or delivery dates; hand anything about money or contracts to the lead."
  @old_customer_support_short_zh "在客服群里回答客户和同事的问题，收集反复出现的问题和反馈，整理给团队。红线：绝不承诺退款、折扣或交付日期；涉及钱和合同的事交给主管。"
  @old_internal_support_short_zh "在内部客服支持群里帮同事答疑，收集反复出现的客户问题与反馈并整理给团队。红线：绝不承诺退款、折扣或交付日期；涉及钱和合同的事交给主管。"
  @superseded_charters %{
    @old_customer_support_short_en => @current_support_short_en,
    @old_internal_support_short_en => @current_support_short_en,
    (@old_customer_support_short_en <> @current_support_style_en) =>
      @current_support_short_en <> @current_support_style_en,
    (@old_internal_support_short_en <> @current_support_style_en) =>
      @current_support_short_en <> @current_support_style_en,
    @old_customer_support_short_zh => @current_support_short_zh,
    @old_internal_support_short_zh => @current_support_short_zh,
    (@old_customer_support_short_zh <> @current_support_style_zh) =>
      @current_support_short_zh <> @current_support_style_zh,
    (@old_internal_support_short_zh <> @current_support_style_zh) =>
      @current_support_short_zh <> @current_support_style_zh
  }
  @charter_limit 16_384
  @name_limit 80
  @default_probation_days 7
  @max_probation_days 90
  @default_timezone "UTC"
  @default_beat_cron "0 9 * * 1-5"
  @digest_cron "0 17 * * 5"
  @max_plugins 20
  @plan_read_limit 65_536
  @lead_candidate_limit 500
  # The badge shows the newest report, at the top of the file.
  @report_read_limit 4_096
  @op "bootstrap_operator"
  @operator_doc "/OPERATOR.md"
  @plan_doc "/PLAN.md"
  @memory_doc "/memory/semantic/agent.md"
  @people_doc "/memory/semantic/people.md"
  @reports_doc "/REPORTS.md"
  @schedule_kinds ~w(beat digest probation day1 day1_report)
  @verify_after_ms 15 * 60_000
  # A one-shot schedule is made only while its time is at most this far
  # behind (Salix fires a past one at once), and not once its run claim says
  # it fired: `one_shot_due?/2`, under the one-shot contract in
  # `DOMAIN_CONCEPTS.md` (AI colleague).
  @one_shot_grace_ms 7 * 86_400_000
  @transient [:unavailable, :timeout]
  # The Group description group triage reads (`SalixIM.GroupTriage`).
  @description_limit 500

  @plan_template """
  # First-month plan

  This file is yours to keep current. Your direct lead reads it in the dashboard.

  ## Plan

  (not written yet: write 3 to 5 items after your Day 1 onboarding)

  ## Findings to confirm with your lead

  (none yet)
  """

  @memory_template """
  # Corrections and team habits

  My lead's corrections and this team's habits, one dated line each. Read before acting, and do not repeat a corrected mistake. Who owns what goes in #{@people_doc}.
  """

  @doc "The role templates a hire may name."
  @spec role_templates() :: [String.t()]
  def role_templates, do: @role_templates

  @doc "The Router's memory files an Operator keeps: its corrections and habits, then who owns what."
  @spec memory_docs() :: [String.t()]
  def memory_docs, do: [@memory_doc, @people_doc]

  @doc "The outbox op that converges an Operator (`BridgeForTeams.Salix.Reconciler`)."
  @spec op() :: String.t()
  def op, do: @op

  @doc "Whether the Swarm is an Operator."
  @spec operator?(Project.t()) :: boolean()
  def operator?(%Project{operator_role_template: template}), do: is_binary(template)

  @doc """
  The Salix schedule id of one Operator schedule (`"beat"`, `"digest"`,
  `"probation"` or `"day1"`): a valid `sch1_` id derived from the Project id,
  so a retried write finds the same definition.
  """
  @spec schedule_id(Project.t() | Ecto.UUID.t(), String.t()) :: String.t()
  def schedule_id(%Project{id: id}, kind), do: schedule_id(id, kind)

  def schedule_id(project_id, kind) when is_binary(project_id) and kind in @schedule_kinds do
    <<n::unsigned-64, _rest::binary>> =
      :crypto.hash(:sha256, "cft-operator-schedule:" <> kind <> ":" <> project_id)

    "sch1_" <> String.pad_leading(Integer.to_string(rem(n, 10_000_000_000_000_000_000)), 19, "0")
  end

  # ---- Hire ----

  @doc """
  What the hire form needs: whether the caller may hire, the org members to
  pick a lead from (name and email; the first #{@lead_candidate_limit} by name, `members_complete` false when there are more), the departments (org admins only), the
  org plugins a hire may enable, the role templates and the defaults.
  A plugin catalog that Salix cannot answer comes back empty with
  `plugins_status: "unavailable"`.
  """
  @spec hire_options(Organization.t(), User.t()) :: map()
  def hire_options(%Organization{} = org, %User{} = actor) do
    {plugins_status, plugins} =
      case org_plugins(org, actor) do
        {:ok, plugins} -> {"ok", plugins}
        {:error, _reason} -> {"unavailable", []}
      end

    can_assign_department = Departments.org_admin?(org.id, actor.id)
    members = lead_candidates(org.id, actor)

    %{
      "can_create" => Projects.can_create_project?(org.id, actor.id),
      "can_assign_department" => can_assign_department,
      "members" => members.listed,
      "members_complete" => members.complete,
      "departments" =>
        if(can_assign_department,
          do:
            Enum.map(Departments.list_departments(org.id), &%{"id" => &1.id, "name" => &1.name}),
          else: []
        ),
      "plugins" => plugins,
      "plugins_status" => plugins_status,
      "handover_sources" => Handover.sources(org, actor),
      "role_templates" => @role_templates,
      "defaults" => %{
        "probation_days" => @default_probation_days,
        "timezone" => @default_timezone,
        "work_beat_cron" => @default_beat_cron,
        "max_probation_days" => @max_probation_days
      }
    }
  end

  # The people a lead may be picked from: one bounded read of the
  # organization's members (as `Memberships.list_org_members/1`, by name),
  # and always the hiring member, who is the default lead.
  defp lead_candidates(org_id, %User{} = actor) do
    read =
      from(m in OrgMembership,
        join: u in User,
        on: u.id == m.user_id,
        where: m.org_id == ^org_id,
        order_by: [asc: fragment("lower(coalesce(?, ?))", u.name, u.email), asc: u.id],
        limit: ^(@lead_candidate_limit + 1),
        select: %{"id" => u.id, "name" => u.name, "email" => u.email}
      )
      |> Repo.all()

    listed = Enum.take(read, @lead_candidate_limit)

    listed =
      if Enum.any?(listed, &(&1["id"] == actor.id)),
        do: listed,
        else: listed ++ [%{"id" => actor.id, "name" => actor.name, "email" => actor.email}]

    %{listed: listed, complete: length(read) <= @lead_candidate_limit}
  end

  @doc """
  Hire an AI colleague: one `"standard"` Swarm (`Projects.create_project/3`,
  with its permission, quota and governance checks) with the Operator profile,
  the Router's initial instructions, an `admin` grant for the lead and one
  `"bootstrap_operator"` outbox row, all in one transaction.

  `params`: `name` (required; the slug is derived and made unique),
  `role_template` (`role_templates/0`), `charter` (1 to #{@charter_limit}
  bytes), optional `lead_user_id` (an org member; the caller by default),
  `probation_days` (0 to #{@max_probation_days}, #{@default_probation_days}
  by default; 0 skips probation; it counts from Day 1, and until then its
  end is the hire plus the days), `plugin_ids` (org plugins, at most
  #{@max_plugins}), `department_id`, `timezone` (IANA, `"UTC"` by default)
  and `work_beat_cron` (5 fields, `"#{@default_beat_cron}"` by default).

  Under strict Swarm governance a lead other than the caller is the Swarm's
  only explicit lead: the caller's own creator grant is not kept.
  """
  @spec hire(Organization.t(), User.t(), map()) :: {:ok, Project.t()} | {:error, term()}
  def hire(%Organization{} = org, %User{} = actor, params) when is_map(params) do
    params = stringify(params)

    with true <- Projects.can_create_project?(org.id, actor.id) || {:error, :forbidden},
         {:ok, name} <- name(params["name"]),
         {:ok, template} <- template(params["role_template"]),
         {:ok, charter} <- charter(params["charter"]),
         {:ok, days} <- probation_days(Map.get(params, "probation_days")),
         {:ok, lead} <- lead(org, Map.get(params, "lead_user_id") || actor.id),
         {:ok, timezone} <- timezone(params["timezone"]),
         {:ok, cron} <- cron(params["work_beat_cron"]),
         {:ok, plugin_ids} <- plugin_ids(org, actor, params["plugin_ids"]),
         {:ok, handover} <- Handover.source(org, actor, params["handover_from_project_id"]) do
      now = SystemsClock.utc_now()
      profile = profile(template, charter, days, lead, now)

      payload = %{
        "project_id" => nil,
        "mode" => "bootstrap",
        "plugin_ids" => plugin_ids,
        "timezone" => timezone,
        "work_beat_cron" => cron,
        "actor_user_id" => actor.id,
        "handover_from_project_id" => handover
      }

      Projects.create_project(
        org.id,
        %{"name" => name, "slug" => slug(name), "department_id" => params["department_id"]},
        creator_user_id: actor.id,
        operator: profile,
        router_system_prompt: system_prompt(org, name, profile, lead),
        after_create: fn project, _router ->
          after_hire(org, project, actor, lead, payload)
        end
      )
    end
  end

  defp after_hire(org, project, actor, lead, payload) do
    with :ok <- grant_lead(org, project, actor, lead) do
      enqueue(project, %{payload | "project_id" => project.id})
    end
  end

  # The lead holds an explicit `admin` grant. Under strict Swarm governance
  # the creator's grant goes first, so the lead is the Swarm's only lead.
  defp grant_lead(_org, _project, %User{id: id}, %User{id: id}), do: :ok

  defp grant_lead(org, project, actor, lead) do
    if SwarmGovernance.strict?(org.id) do
      Repo.delete_all(
        from(m in ProjectMembership,
          where: m.project_id == ^project.id and m.user_id == ^actor.id
        )
      )
    end

    case Memberships.put_project_member(project.id, lead.id, "admin", actor_user_id: actor.id) do
      {:ok, _membership} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- Changes after hire ----

  @doc """
  Change an Operator, or make an existing `"standard"` Swarm one. Only a
  Swarm `admin` (an org owner included) may; anyone else gets
  `{:error, :forbidden}`.

  `params` may carry `charter`, `role_template`, `lead_user_id`,
  `probation_days` (restarts the probation from now, and before Day 1 the
  start of Day 1 restarts it again; 0 ends it) and
  `graduate: true` (ends the probation). A Swarm that is not an Operator yet
  needs `role_template` and `charter`; it also takes the hire options
  `probation_days`, `lead_user_id`, `plugin_ids`, `timezone` and
  `work_beat_cron`, and is bootstrapped like a hire. In both cases the Router
  instructions, `/OPERATOR.md` and the probation review schedule follow.

  `opts`: `probation_ends_at:` the probation end the decision was made on
  (a chat decision, `ProbationChat`); when the row holds another one by
  then, nothing changes and the answer is `{:error, :probation_changed}`.
  """
  @spec update_operator(Organization.t(), Project.t(), User.t(), map(), keyword()) ::
          {:ok, Project.t()} | {:error, term()}
  def update_operator(
        %Organization{} = org,
        %Project{} = project,
        %User{} = actor,
        params,
        opts \\ []
      )
      when is_map(params) do
    params = stringify(params)
    upgrade? = not operator?(project)

    with :ok <- manageable(org, project, actor),
         {:ok, changes, payload} <- operator_changes(org, project, actor, params, upgrade?) do
      Repo.transaction(fn ->
        locked = Repo.one!(from(p in Project, where: p.id == ^project.id, lock: "FOR UPDATE"))
        before = locked

        with :ok <- still_changeable(locked, upgrade?),
             :ok <- same_probation(locked, opts),
             {:ok, updated} <-
               locked
               |> Ecto.Changeset.change()
               |> Project.put_operator(Map.merge(profile_of(locked), changes))
               |> Repo.update(),
             :ok <- ensure_lead_grant(updated, current_lead(updated), actor),
             :ok <- enqueue(updated, Map.put(payload, "project_id", updated.id)),
             {:ok, _audit} <- audit(updated, actor, before, upgrade?) do
          updated
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  # Read again under the row lock: the Swarm may have been archived, or made
  # an Operator by someone else, since it was loaded.
  defp still_changeable(%Project{kind: "standard", archived_at: nil} = locked, upgrade?) do
    if operator?(locked) == upgrade?, do: {:error, :conflict}, else: :ok
  end

  defp still_changeable(_locked, _upgrade?), do: {:error, :not_found}

  # A decision made on one probation state does not apply to another: a late
  # chat extension does not reopen a confirmed probation, nor a late
  # confirmation end an extended one.
  defp same_probation(locked, opts) do
    case Keyword.fetch(opts, :probation_ends_at) do
      {:ok, seen} ->
        if locked.operator_probation_ends_at == seen,
          do: :ok,
          else: {:error, :probation_changed}

      :error ->
        :ok
    end
  end

  defp operator_changes(org, project, actor, params, true = _upgrade?) do
    default_lead = List.first(Memberships.explicit_project_admin_ids(project.id)) || actor.id

    with {:ok, template} <- template(params["role_template"]),
         {:ok, charter} <- charter(params["charter"]),
         {:ok, days} <- probation_days(Map.get(params, "probation_days")),
         {:ok, lead} <- lead(org, Map.get(params, "lead_user_id") || default_lead),
         {:ok, timezone} <- timezone(params["timezone"]),
         {:ok, cron} <- cron(params["work_beat_cron"]),
         {:ok, plugin_ids} <- plugin_ids(org, actor, params["plugin_ids"]) do
      {:ok, profile(template, charter, days, lead, SystemsClock.utc_now()),
       %{
         "mode" => "bootstrap",
         "plugin_ids" => plugin_ids,
         "timezone" => timezone,
         "work_beat_cron" => cron,
         "actor_user_id" => actor.id
       }}
    end
  end

  defp operator_changes(org, _project, actor, params, false = _upgrade?) do
    now = SystemsClock.utc_now()

    steps = [
      {"charter", fn v -> with {:ok, c} <- charter(v), do: {:ok, %{"operator_charter" => c}} end},
      {"role_template",
       fn v -> with {:ok, t} <- template(v), do: {:ok, %{"operator_role_template" => t}} end},
      {"lead_user_id",
       fn v -> with {:ok, l} <- lead(org, v), do: {:ok, %{"operator_lead_user_id" => l.id}} end},
      {"probation_days",
       fn v ->
         with {:ok, days} <- probation_days(v) do
           {:ok,
            %{
              "operator_probation_days" => days,
              "operator_probation_ends_at" => ends_at(days, now)
            }}
         end
       end},
      {"graduate",
       fn
         true -> {:ok, %{"operator_probation_ends_at" => nil}}
         _other -> {:error, :invalid_graduate}
       end}
    ]

    changes =
      Enum.reduce_while(steps, {:ok, %{}}, fn {key, fun}, {:ok, acc} ->
        case Map.fetch(params, key) do
          :error ->
            {:cont, {:ok, acc}}

          {:ok, value} ->
            case fun.(value) do
              {:ok, change} -> {:cont, {:ok, Map.merge(acc, change)}}
              {:error, _} = error -> {:halt, error}
            end
        end
      end)

    case changes do
      # Ending the probation and giving it a new length contradict each other.
      {:ok, _change}
      when is_map_key(params, "graduate") and is_map_key(params, "probation_days") ->
        {:error, {:invalid, "graduate"}}

      {:ok, change} when change == %{} ->
        {:error, :no_changes}

      {:ok, change} ->
        {:ok, change, %{"mode" => "sync", "actor_user_id" => actor.id}}

      error ->
        error
    end
  end

  # The lead keeps an explicit `admin` grant. Under strict Swarm governance a
  # Swarm that another member leads already answers `:swarm_lead_exists`.
  defp ensure_lead_grant(_project, nil, _actor), do: :ok

  defp ensure_lead_grant(project, %User{} = lead, actor) do
    case Memberships.project_grant(project.id, lead.id) do
      {:ok, "admin"} ->
        :ok

      _none ->
        case Memberships.put_project_member(project.id, lead.id, "admin", actor_user_id: actor.id) do
          {:ok, _membership} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp audit(project, actor, before, upgrade?) do
    fields =
      ~w(operator_role_template operator_charter operator_probation_days operator_probation_ends_at operator_lead_user_id)a
      |> Enum.filter(&(Map.get(before, &1) != Map.get(project, &1)))
      |> Enum.map(&Atom.to_string/1)

    Observability.record_audit(%{
      org_id: project.org_id,
      actor_user_id: actor.id,
      action: if(upgrade?, do: "project.operator_enabled", else: "project.operator_updated"),
      resource_type: "project",
      resource_id: project.id,
      resource_label: project.name,
      result: "ok",
      request_id: SystemsRuntime.Proc.uuid(),
      metadata: %{"project_id" => project.id, "changed_fields" => fields}
    })
  end

  @doc """
  Pause or resume an Operator's work. `operator_paused_at` is written,
  with its bootstrap rows; chat intake and group listening read it, so they
  stop or start once it commits. A pause first marks the Group `operator`
  (the intake checks only marked Groups): a failure there is the answer, and
  nothing is paused. Then its schedules are paused or resumed in Salix,
  and a failure there is the answer; the bootstrap rows set them too. A
  schedule that does not exist yet is made in the right status. Its Loops
  are left as they are: a person pauses or ends them on the Loops page.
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
         :ok <- if(paused?, do: ensure_group_description(org, project), else: :ok),
         {:ok, project} <- write_paused(project, paused?),
         :ok <- set_schedules_paused(project, paused?, actor) do
      {:ok, %{"paused" => paused?}}
    end
  end

  defp set_schedules_paused(project, paused?, actor) do
    Enum.reduce_while(@schedule_kinds, :ok, fn kind, :ok ->
      case Schedules.set_project_schedule_paused(
             project,
             schedule_id(project, kind),
             paused?,
             actor_user_id: actor.id
           ) do
        {:ok, _schedule} -> {:cont, :ok}
        {:error, :not_found} -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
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

      with {1, [updated]} <- Repo.update_all(query, []),
           :ok <- enqueue(updated, %{"project_id" => updated.id, "mode" => "sync"}) do
        updated
      else
        {0, _none} -> Repo.rollback(:not_found)
        {:error, reason} -> Repo.rollback(reason)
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

  # ---- Badge ----

  @doc """
  The Operator's badge: profile and probation state, lead, `/PLAN.md`,
  its chat connects and Day 1, enabled plugins and the five schedules. Each Salix
  read that fails answers `"unavailable"` for its own block only.
  """
  @spec overview(Organization.t(), Project.t(), User.t()) ::
          {:ok, map()} | {:error, :not_operator}
  def overview(%Organization{} = org, %Project{} = project, %User{} = viewer) do
    if operator?(project) do
      now = SystemsClock.utc_now()
      router = router(project)
      schedules = schedules_block(project)

      {:ok,
       %{
         "operator" => %{
           "role_template" => project.operator_role_template,
           "charter" => charter_of(project),
           "probation_days" => project.operator_probation_days,
           "probation_ends_at" => project.operator_probation_ends_at,
           "probation_days_left" => days_left(project.operator_probation_ends_at, now),
           "day1_started" => not is_nil(project.operator_greeted_at),
           "status" => status(project, not is_nil(project.operator_paused_at))
         },
         "lead" => lead_block(project),
         "router_agent_id" => router && router.id,
         "plan" => plan_block(router),
         "report" => report_block(router),
         "channels" => channels_block(org, project),
         "plugins" => plugins_block(org, project, viewer),
         "schedules" => schedules
       }
       |> Map.merge(Handover.block(project, router, viewer))}
    else
      {:error, :not_operator}
    end
  end

  # The Swarm's chat connects, from one read of its Salix IM connects (not
  # the OAuth tool accounts the Overview lists as apps): `chat_providers`, the
  # providers of the connects not disabled (Slack once its install completed);
  # `day1_ready`, whether one can start Day 1 (`Reachability.ready?/1`, the
  # rule Day 1 uses); `day1_started`, whether Day 1 started
  # (`operator_greeted_at`);
  # `missing_group_messages`, whether a Feishu or Lark app not disabled was told
  # it lacks the scope to receive group messages that do not mention it
  # (`missing_scopes`, recorded when a read was refused); and, only with a
  # Slack chat, `slack_group_triage`, whether the organization is on Slack
  # group triage (its channels are then picked in group triage), from the
  # Group's triage overview: `nil` without a Slack chat or when that read
  # fails, which leaves the rest as it is. A read of the connects that fails
  # answers `"unavailable"`, never "no chats".
  defp channels_block(org, %Project{salix_group_id: group_id} = project)
       when is_binary(group_id) do
    case group_connects(group_id) do
      {:ok, connects} ->
        channels = channels(project, connects)

        Map.put(
          channels,
          "slack_group_triage",
          if("slack" in channels["chat_providers"], do: slack_group_triage(org, group_id))
        )

      :unavailable ->
        %{"status" => "unavailable"}
    end
  end

  defp channels_block(_org, project),
    do: project |> channels([]) |> Map.put("slack_group_triage", nil)

  defp group_connects(group_id) do
    case Client.impl().list_group_im_connects(group_id, nil) do
      {:ok, connects} when is_list(connects) -> {:ok, connects}
      _unavailable -> :unavailable
    end
  rescue
    _exception -> :unavailable
  end

  defp slack_group_triage(org, group_id) do
    case BridgeForTeams.LarkSuiteTriage.call(org, group_id, :overview, %{}) do
      {:ok, %{slack_group_triage: on?}} when is_boolean(on?) -> on?
      _unread -> nil
    end
  rescue
    _exception -> nil
  catch
    :exit, _reason -> nil
  end

  defp channels(project, connects) do
    live = Enum.filter(connects, &(&1["disabled_at"] in [nil, "", 0]))

    %{
      "status" => "ok",
      "chat_providers" =>
        for(
          %{"provider" => provider} = connect when is_binary(provider) <- live,
          provider != "slack" or connect["oauth_completed_at"] not in [nil, "", 0],
          uniq: true,
          do: provider
        ),
      "day1_ready" => Enum.any?(connects, &Reachability.ready?/1),
      "day1_started" => not is_nil(project.operator_greeted_at),
      "missing_group_messages" =>
        Enum.any?(live, fn connect ->
          connect["provider"] in ["feishu", "lark"] and
            "im:message.group_msg" in List.wrap(connect["missing_scopes"])
        end)
    }
  end

  defp status(_project, true = _paused), do: "paused"
  defp status(%Project{operator_probation_ends_at: nil}, _paused), do: "active"
  defp status(_project, _paused), do: "probation"

  defp days_left(nil, _now), do: nil

  defp days_left(ends_at, now) do
    seconds = DateTime.diff(ends_at, now, :second)
    if seconds <= 0, do: 0, else: div(seconds + 86_399, 86_400)
  end

  defp lead_block(project) do
    case current_lead(project) do
      %User{} = user ->
        %{"id" => user.id, "name" => user.name, "email" => user.email}

      _none ->
        nil
    end
  end

  defp plan_block(nil), do: %{"status" => "unavailable"}

  defp plan_block(%Agent{} = router) do
    case Client.impl().read_agent_file(router.salix_agent_id, @plan_doc) do
      {:ok, body} when is_binary(body) ->
        if String.trim(body) == String.trim(@plan_template) do
          %{"status" => "pending"}
        else
          case utf8_prefix(body, @plan_read_limit) do
            nil ->
              %{"status" => "unavailable"}

            content ->
              %{
                "status" => "ready",
                "content" => content,
                "truncated" => byte_size(content) < byte_size(body)
              }
          end
        end

      {:error, :not_found} ->
        %{"status" => "pending"}

      _error ->
        %{"status" => "unavailable"}
    end
  end

  # The weekly reports the Router keeps, newest first: the start of the file.
  defp report_block(nil), do: %{"status" => "unavailable"}

  defp report_block(%Agent{} = router) do
    case Client.impl().read_agent_file(router.salix_agent_id, @reports_doc) do
      {:ok, body} when is_binary(body) ->
        case utf8_prefix(body, @report_read_limit) do
          nil ->
            %{"status" => "unavailable"}

          content ->
            %{
              "status" => if(String.trim(content) == "", do: "pending", else: "ready"),
              "content" => content,
              "truncated" => byte_size(content) < byte_size(body)
            }
        end

      {:error, :not_found} ->
        %{"status" => "pending"}

      _error ->
        %{"status" => "unavailable"}
    end
  end

  # At most `limit` bytes of `body`, cut on a character boundary; nil when
  # the file is not UTF-8 text.
  defp utf8_prefix(body, limit) when byte_size(body) <= limit,
    do: if(String.valid?(body), do: body)

  defp utf8_prefix(body, limit) do
    Enum.find_value(limit..max(limit - 3, 0)//-1, fn size ->
      prefix = binary_part(body, 0, size)
      if String.valid?(prefix), do: prefix
    end)
  end

  defp plugins_block(org, project, viewer) do
    case Plugins.list_project_plugins(org.id, project.id, actor_user_id: viewer.id) do
      {:ok, %{definitions: definitions, enablement_by_id: by_id}} ->
        %{
          "status" => "ok",
          "enabled" =>
            definitions
            |> Enum.filter(&(Plugins.product_plugin?(&1) and Plugins.enabled?(&1, by_id)))
            |> Enum.map(&%{"plugin_id" => &1["plugin_id"], "name" => &1["name"]})
        }

      _error ->
        %{"status" => "unavailable", "enabled" => []}
    end
  end

  defp schedules_block(project) do
    ids = Map.new(@schedule_kinds, &{schedule_id(project, &1), &1})

    case Schedules.list_project_schedules(project) do
      {:ok, schedules} ->
        items =
          for %{"id" => id} = schedule <- schedules, kind = ids[id], kind != nil do
            %{
              "kind" => kind,
              "id" => id,
              "paused" => schedule["status"] == "paused",
              "cron" => schedule["cron"],
              "timezone" => schedule["timezone"],
              "run_at" => schedule["run_at"],
              "next_fire_at" => schedule["next_fire_at"],
              "last_run" => schedule["last_run"]
            }
          end

        %{"status" => "ok", "items" => Enum.sort_by(items, &kind_rank(&1["kind"]))}

      {:error, _reason} ->
        %{"status" => "unavailable", "items" => []}
    end
  end

  defp kind_rank(kind), do: Enum.find_index(@schedule_kinds, &(&1 == kind))

  # ---- Outbox ----

  @doc """
  The ids of the Operator's own schedules (`[]` for another Swarm). Archiving
  deletes them, so they do not block it.
  """
  @spec own_schedule_ids(Project.t()) :: [String.t()]
  def own_schedule_ids(%Project{} = project) do
    if operator?(project), do: Enum.map(@schedule_kinds, &schedule_id(project, &1)), else: []
  end

  @doc false
  @spec after_archive(Project.t()) :: :ok
  def after_archive(%Project{} = project) do
    # The caller's struct may predate an upgrade: read the row as it is now.
    if operator?(Repo.get!(Project, project.id)),
      do: enqueue(project, %{"project_id" => project.id, "mode" => "retire"}),
      else: :ok
  end

  @doc false
  # `BridgeForTeams.Operators.Reachability`: the Swarm has a ready chat connect now.
  @spec enqueue_reachable(Project.t()) :: :ok | {:error, term()}
  def enqueue_reachable(%Project{} = project),
    do: enqueue(project, %{"project_id" => project.id, "mode" => "reachable"})

  @doc """
  Called in the transaction that removes `user_id` from the organization:
  each Operator they lead converges again, so its badge, Router instructions
  and `/OPERATOR.md` say it has no lead until an admin names one.
  """
  @spec enqueue_led_by(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | {:error, term()}
  def enqueue_led_by(org_id, user_id) do
    from(p in Project,
      where:
        p.org_id == ^org_id and p.operator_lead_user_id == ^user_id and
          is_nil(p.archived_at) and not is_nil(p.operator_role_template)
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn project, :ok ->
      case enqueue(project, %{"project_id" => project.id, "mode" => "sync"}) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @refresh_limit 200

  @doc """
  Queue a sync (and its verify row) for one page of AI colleagues of active
  Projects of active organizations, in id order, so a release that changes their instructions reaches
  the ones hired before it: each row writes the Router's instructions and
  `/OPERATOR.md` only where they differ. Run it again with `after:` set to the
  answer's `next` until `next` is nil. Options: `after:` (a Project id),
  `limit:` (1 to #{@refresh_limit}, #{@refresh_limit} by default) and
  `org_id:`. Safe to run more than once.
  """
  @spec enqueue_prompt_refresh(keyword()) ::
          {:ok, %{enqueued: non_neg_integer(), next: Ecto.UUID.t() | nil}} | {:error, term()}
  def enqueue_prompt_refresh(opts \\ []) do
    limit = opts |> Keyword.get(:limit, @refresh_limit) |> max(1) |> min(@refresh_limit)

    query =
      from(p in Project,
        join: o in Organization,
        on: o.id == p.org_id,
        where:
          is_nil(p.archived_at) and not is_nil(p.operator_role_template) and
            p.status == "active" and o.status == "active",
        order_by: [asc: p.id],
        limit: ^limit
      )

    query =
      case Keyword.get(opts, :after) do
        nil -> query
        after_id -> from(p in query, where: p.id > ^after_id)
      end

    query =
      case Keyword.get(opts, :org_id) do
        nil -> query
        org_id -> from(p in query, where: p.org_id == ^org_id)
      end

    projects = Repo.all(query)

    projects
    |> Enum.reduce_while(:ok, fn project, :ok ->
      case enqueue(project, %{"project_id" => project.id, "mode" => "sync"}) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
    |> case do
      :ok ->
        next = if length(projects) == limit, do: List.last(projects).id
        {:ok, %{enqueued: length(projects), next: next}}

      error ->
        error
    end
  end

  # Each change commits two rows: a sync row, and a verify row that may run
  # no earlier than `@verify_after_ms` later. A row may run late, twice or
  # overlapping with another; both converge from the Project as it is when
  # they run. A write that lands in Salix after both (a timed-out request of
  # an older state) stays until a later change syncs again.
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
  Apply one `"bootstrap_operator"` row. An archived Swarm's five schedules are
  deleted; a missing Swarm, or one that is no longer an Operator, is skipped.
  While the Swarm's Group or Router is still being created the row waits
  (`{:transient, :group_create_pending}`). Otherwise it first starts Day 1
  when the Swarm has a ready chat connect and has not started it (which
  starts the probation from then), then writes `/OPERATOR.md`, writes
  `/PLAN.md` only when it does not exist, and makes the probation review
  schedule match the profile; a `"bootstrap"` row also enables its plugins
  and creates the beat and digest schedules that do not exist; last, a
  greeted Swarm's Day 1 schedules are made while they are due.
  """
  @spec bootstrap_from_outbox(map()) :: {:ok, atom()} | {:error, term()}
  def bootstrap_from_outbox(payload) when is_map(payload) do
    case Repo.get(Project, payload["project_id"] || "") do
      nil ->
        {:ok, :skipped}

      %Project{archived_at: %DateTime{}} = project ->
        retire(project)

      %Project{} = project ->
        cond do
          not operator?(project) -> {:ok, :skipped}
          payload["mode"] == "sync" and not active?(project) -> {:ok, :skipped}
          true -> converge_live(project, payload)
        end
    end
  rescue
    Ecto.Query.CastError -> {:ok, :skipped}
  end

  # A sync of a suspended organization or an inactive Project starts no Day 1
  # and makes no schedule. Archiving keeps its own retire path above.
  defp active?(%Project{status: "active", org_id: org_id}),
    do: match?(%Organization{status: "active"}, Repo.get(Organization, org_id))

  defp active?(_project), do: false

  # Read the Project again after converging: an archive that committed
  # meanwhile has its own retire row, which may have run already, so retire
  # here too; inputs that changed meanwhile may have been written over by
  # this run, so it runs again. The verify row is the later sync for what
  # this misses. The comparison is with the row the run projected (`used`):
  # the start of Day 1 moves the probation end within the run, and the run
  # projects the row as read after it.
  defp converge_live(project, payload) do
    with {:ok, :converged, used} <- converge(project, payload) do
      case Repo.get(Project, project.id) do
        %Project{archived_at: nil} = current ->
          if inputs(current) == inputs(used),
            do: {:ok, :converged},
            else: {:error, {:transient, :changed}}

        _archived_or_gone ->
          retire(project)
      end
    end
  end

  # What the instructions, `/OPERATOR.md` and the schedules follow.
  defp inputs(project) do
    lead = current_lead(project)

    {project.name, profile_of(project), lead && lead.id, project.operator_paused_at,
     project.operator_greeted_at}
  end

  defp retire(project) do
    Enum.reduce_while(@schedule_kinds, {:ok, :retired}, fn kind, acc ->
      case Client.impl().delete_schedule(schedule_id(project, kind)) do
        :ok -> {:cont, acc}
        {:error, :not_found} -> {:cont, acc}
        {:error, reason} -> {:halt, {:error, {:transient, reason}}}
      end
    end)
  end

  defp converge(project, payload) do
    org = Repo.get!(Organization, project.org_id)
    bootstrap? = payload["mode"] == "bootstrap"

    with %Agent{} = router <- router(project) || {:error, :no_router},
         :ok <- provisioned(project, router),
         # First: the start of Day 1 moves the probation end, and every step
         # below projects the row as read after it.
         {:ok, project} <- start_day1(project, payload),
         lead = current_lead(project),
         :ok <- ensure_router_prompt(org, project, router, lead, payload),
         :ok <- ensure_group_description(org, project),
         :ok <- write_changed(router, @operator_doc, operator_doc(org, project, lead)),
         :ok <- ensure_doc(router, @plan_doc, @plan_template),
         :ok <- ensure_doc(router, @memory_doc, @memory_template),
         # A verify row does not enable them again: the lead may have turned
         # one off since.
         :ok <-
           if(bootstrap? and payload["verify"] != true,
             do: enable_plugins(org, project, payload),
             else: :ok
           ),
         status = schedule_status(project),
         :ok <- if(bootstrap?, do: ensure_beat(project, router, payload, status), else: :ok),
         :ok <- converge_probation(project, router, status),
         :ok <- if(greet?(project), do: greet(project, router, status), else: :ok),
         :ok <- align_status(project, status),
         # Last: a copy of what a predecessor left, for a row that names one.
         :ok <- Handover.write(org, router, payload) do
      {:ok, :converged, project}
    end
  end

  # The Router's instructions follow the profile through the Agent's
  # configuration owner (`Agents.update_agent/3`), only when they differ. A
  # Router-only prompt would hide the role's prompt, so it is cleared.
  defp ensure_router_prompt(org, project, router, lead, payload) do
    prompt =
      system_prompt(
        org,
        project.name,
        profile_of(project)
        |> Map.put("operator_charter", charter_of(project))
        |> Map.put("operator_greeted_at", project.operator_greeted_at),
        lead
      )

    with {:ok, current} <- Agents.resolve_agent(router) do
      if current.salix["system_prompt"] == prompt and
           current.salix["router_system_prompt"] in [nil, ""] do
        :ok
      else
        case Agents.update_agent(
               current,
               %{"system_prompt" => prompt, "router_system_prompt" => ""},
               actor_user_id: payload["actor_user_id"],
               actor_label: "Comma for Teams"
             ) do
          {:ok, _agent} ->
            :ok

          # Recoverable: the Router is still being made or moved, or the write
          # may have landed (the next try reads it back and skips). Anything
          # else fails the row, which the reconciler logs and records.
          {:error, reason}
          when reason in [
                 :agent_provisioning,
                 :agent_configuration_transfer_in_progress,
                 :mutation_outcome_unknown
               ] ->
            {:error, {:transient, reason}}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  defp provisioned(project, router) do
    pending =
      from(r in ReconcileOutbox,
        where:
          r.status == "pending" and
            ((r.aggregate == "project" and r.aggregate_id == ^project.id and
                r.op == "create_group") or
               (r.aggregate == "agent" and r.aggregate_id == ^router.id and
                  r.op == "create_owned_agent"))
      )
      |> Repo.exists?()

    if pending, do: {:error, {:transient, :group_create_pending}}, else: :ok
  end

  defp write(router, path, body) do
    case Client.impl().write_agent_file(router.salix_agent_id, path, body) do
      {:ok, _receipt} -> :ok
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A product-owned document is written only when it differs: each change
  # converges twice, and a write makes a new version of the file. One that
  # cannot be read is written (a failing write then fails the row).
  defp write_changed(router, path, body) do
    case Client.impl().read_agent_file(router.salix_agent_id, path) do
      {:ok, ^body} -> :ok
      _missing_or_other -> write(router, path, body)
    end
  end

  # A document the Router keeps is written only when it does not exist yet:
  # Salix checks that in the commit, so a first save by the Router is kept.
  defp ensure_doc(router, path, template) do
    case Client.impl().create_agent_file(router.salix_agent_id, path, template) do
      {:ok, _receipt} -> :ok
      {:error, :exists} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A plugin that is gone, or that the hiring member may no longer enable,
  # is skipped: the hire's other steps still converge.
  defp enable_plugins(org, project, payload) do
    Enum.reduce_while(List.wrap(payload["plugin_ids"]), :ok, fn plugin_id, :ok ->
      case Plugins.enable_project_plugin(org.id, project.id, plugin_id,
             actor_user_id: payload["actor_user_id"]
           ) do
        {:ok, _enablement} ->
          {:cont, :ok}

        {:error, reason} when reason in @transient ->
          {:halt, {:error, reason}}

        {:error, reason} ->
          Logger.warning("operator plugin skipped", reason: inspect(reason))
          {:cont, :ok}
      end
    end)
  end

  # The schedules follow `operator_paused_at`: made in that status, and an
  # existing one set to it. One its archived agent paused stays as it is.
  defp schedule_status(%Project{operator_paused_at: nil}), do: "active"
  defp schedule_status(%Project{}), do: "paused"

  defp align_status(project, status) do
    Enum.reduce_while(@schedule_kinds, :ok, fn kind, :ok ->
      id = schedule_id(project, kind)

      result =
        case Client.impl().get_schedule(id) do
          {:ok, %{"status" => ^status}} -> :ok
          {:ok, %{"paused_by" => "archive"}} -> :ok
          {:ok, _other} -> Client.impl().update_schedule(id, %{"status" => status})
          {:error, :not_found} -> :ok
          {:error, reason} -> {:error, reason}
        end

      case result do
        {:ok, _schedule} -> {:cont, :ok}
        :ok -> {:cont, :ok}
        {:error, :not_found} -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp ensure_beat(project, router, payload, status) do
    with :ok <-
           create_once(project, "beat", router, status, %{
             "name" => "Work beat",
             "cron" => payload["work_beat_cron"] || @default_beat_cron,
             "timezone" => payload["timezone"] || @default_timezone,
             "prompt" => beat_prompt()
           }) do
      create_once(project, "digest", router, status, %{
        "name" => "Weekly report to your lead",
        "cron" => @digest_cron,
        "timezone" => payload["timezone"] || @default_timezone,
        "prompt" => digest_prompt()
      })
    end
  end

  @doc """
  Whether the one-shot schedule `id` should exist for its occurrence at
  `run_at` (ms): at most 7 days late, and not fired. Salix's run claim for
  `(id, run_at)` is what says it fired (`Client.schedule_run_claimed?/2`,
  kept 30 days, whatever session it reached), so a fired occurrence is not
  made again. Reading the claim and making the schedule are two calls: two
  runs that both read no claim may still make it again after it fired. Then
  the same Router session declines it, but a session the Router changed to
  meanwhile accepts it again (the contract, `DOMAIN_CONCEPTS.md`). Past 7
  days it is not made, so it may run 0 times.
  """
  @spec one_shot_due?(String.t(), integer()) :: {:ok, boolean()} | {:error, term()}
  def one_shot_due?(id, run_at) when is_binary(id) and is_integer(run_at) do
    now_ms = SystemsClock.system_time(:millisecond)

    # The claim is read even for a time still ahead here: Salix's clock,
    # which made the claim, may be ahead of this node's.
    if run_at + @one_shot_grace_ms <= now_ms do
      {:ok, false}
    else
      case Client.impl().schedule_run_claimed?(id, run_at) do
        {:ok, claimed?} -> {:ok, not claimed?}
        # Not knowing is no answer: the row runs again.
        {:error, reason} -> {:error, {:transient, reason}}
      end
    end
  end

  # Day 1 starts when the Swarm first has a ready chat connect
  # (`BridgeForTeams.Operators.Reachability`). Every row checks while it has
  # not: a connect event that was lost, or an existing Swarm made an Operator,
  # still starts it. The row that starts it (`Reachability.start/2`) also
  # starts the probation from then; when it sets the end of a running
  # probation (whether or not the end changed), it commits a sync and a verify
  # row for it in the same transaction, as every change does, so a run that
  # read the row before and writes the old end late is set right. A replay starts nothing and commits no row. The
  # row as it is after the start is returned.
  defp start_day1(%Project{operator_greeted_at: %DateTime{}} = project, _payload),
    do: {:ok, project}

  defp start_day1(project, payload) do
    ready =
      if payload["mode"] == "reachable",
        do: {:ok, true},
        else: Reachability.ready_connect?(project)

    with {:ok, true} <- ready,
         :ok <-
           Reachability.start(project, &enqueue(&1, %{"project_id" => &1.id, "mode" => "sync"})) do
      {:ok, Repo.get(Project, project.id) || project}
    else
      {:ok, false} -> {:ok, project}
      {:error, reason} -> {:error, reason}
    end
  end

  # Once greeted, a row within the grace makes either occurrence again only
  # while `one_shot_due?/2` finds it not fired: worth running while its
  # latest occurrence (the Day 1 report) is in its recovery window.
  defp greet?(%Project{operator_greeted_at: %DateTime{} = at}),
    do:
      Reachability.last_run_at(at) + @one_shot_grace_ms >
        SystemsClock.system_time(:millisecond)

  defp greet?(_project), do: false

  defp greet(project, router, status) do
    Reachability.greet(project, fn kind, run_at, prompt ->
      case one_shot_due?(schedule_id(project, kind), run_at) do
        {:ok, true} ->
          create_once(project, kind, router, status, %{
            "name" => schedule_name(kind),
            "run_at" => run_at,
            "prompt" => prompt
          })

        {:ok, false} ->
          :ok

        {:error, _reason} = error ->
          error
      end
    end)
  end

  defp schedule_name("day1"), do: "Day 1 report to your lead"
  defp schedule_name("day1_report"), do: "Day 1 plan for your lead"

  # Group triage reads the Group's description to judge whether a topic is
  # this role's (for ordinary `:triage`, only in chats without outside
  # members; for an AI colleague, as internal evaluation input whenever all
  # triggering senders in the batch are internal colleagues). `operator` marks the
  # Group an AI colleague's, so Salix's chat intake asks CFT whether it is
  # paused only for such a Group (`SalixIM.ProviderConnects`); it is set by
  # the first row, and by a pause before that row ran, and never taken off.
  defp ensure_group_description(org, project) do
    description =
      utf8_prefix(
        "#{@role_titles[project.operator_role_template]}. #{charter_of(project)}",
        @description_limit
      ) || @role_titles[project.operator_role_template]

    attrs = %{"description" => description, "operator" => true}

    # Written only where it differs; a failed read writes it.
    with {:ok, %{} = group} <- Client.impl().get_group(project.salix_group_id),
         true <- Map.take(group, Map.keys(attrs)) == attrs do
      :ok
    else
      _differs_or_unread ->
        case Client.impl().update_group(project.salix_group_id, org.salix_tenant_id, attrs) do
          {:ok, _group} -> :ok
          :ok -> :ok
          {:error, reason} when reason in @transient -> {:error, {:transient, reason}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # The probation review fires once, at the probation end. It is moved when
  # the probation changes and deleted when it ends early. One whose end
  # passed is still made (a late first bootstrap), unless it fired
  # (`one_shot_due?/2`); Salix fires a past one at once.
  defp converge_probation(project, router, status) do
    id = schedule_id(project, "probation")

    case project.operator_probation_ends_at do
      %DateTime{} = ends_at ->
        run_at = DateTime.to_unix(ends_at, :millisecond)

        with {:ok, true} <- one_shot_due?(id, run_at),
             {:error, :not_found} <- move_one_shot(id, run_at) do
          create_once(project, "probation", router, status, %{
            "name" => "Probation review",
            "run_at" => run_at,
            "prompt" => probation_prompt()
          })
        else
          {:ok, false} -> :ok
          :ok -> :ok
          {:error, reason} -> {:error, reason}
        end

      nil ->
        case Client.impl().delete_schedule(id) do
          :ok -> :ok
          {:error, :not_found} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp move_one_shot(id, run_at) do
    case Client.impl().get_schedule(id) do
      {:ok, %{"run_at" => ^run_at}} ->
        :ok

      {:ok, _other} ->
        with {:ok, _schedule} <- Client.impl().update_schedule(id, %{"run_at" => run_at}),
             do: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_once(project, kind, router, status, attrs) do
    definition =
      Map.merge(attrs, %{
        "id" => schedule_id(project, kind),
        "agent_id" => router.salix_agent_id,
        "status" => status
      })

    case Client.impl().create_schedule(definition) do
      {:ok, _schedule} -> :ok
      {:error, :already_exists} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- Profile, lead and documents ----

  defp profile(template, charter, days, %User{} = lead, now) do
    %{
      "operator_role_template" => template,
      "operator_charter" => charter,
      "operator_probation_days" => days,
      "operator_probation_ends_at" => ends_at(days, now),
      "operator_lead_user_id" => lead.id
    }
  end

  defp profile_of(%Project{} = project) do
    %{
      "operator_role_template" => project.operator_role_template,
      "operator_charter" => project.operator_charter,
      "operator_probation_days" => project.operator_probation_days,
      "operator_probation_ends_at" => project.operator_probation_ends_at,
      "operator_lead_user_id" => project.operator_lead_user_id
    }
  end

  defp charter_of(%Project{operator_role_template: "customer_support", operator_charter: c}),
    do: Map.get(@superseded_charters, c, c)

  defp charter_of(%Project{operator_charter: charter}), do: charter

  defp ends_at(0, _now), do: nil
  defp ends_at(days, now), do: DateTime.add(now, days * 86_400, :second)

  # nil when the lead's account was deleted or they left the organization.
  defp current_lead(%Project{operator_lead_user_id: nil}), do: nil

  defp current_lead(%Project{org_id: org_id, operator_lead_user_id: id}) do
    from(u in User,
      join: m in OrgMembership,
      on: m.user_id == u.id and m.org_id == ^org_id,
      where: u.id == ^id
    )
    |> Repo.one()
  end

  defp router(%Project{id: project_id}) do
    from(a in Agent,
      where: a.project_id == ^project_id and a.role == "router" and a.slot == "router",
      order_by: [asc: a.created_at],
      limit: 1
    )
    |> Repo.one()
  end

  defp person(%User{name: name, email: email}) when is_binary(name) and name != "",
    do: "#{name} <#{email}>"

  defp person(%User{email: email}), do: email
  defp person(nil), do: "not set (ask an organization owner to name one)"

  defp system_prompt(org, name, profile, lead) do
    """
    You are #{name}, an AI colleague at #{org.name}, hired for this role: #{@role_titles[profile["operator_role_template"]]}.

    Your direct lead is #{person(lead)}. Your lead assigns your work, confirms risky actions and decides your probation. Speak to people in the language they use.

    Responsibilities and red lines, as your lead wrote them:

    #{profile["operator_charter"]}

    #{ask_lead_first(org)}

    When you have asked your lead and wait for the answer, end the turn with `end_turn` outcome "done" and no_reply true, so nothing is posted where the question came from. Do not end it with outcome "blocked".

    When you need your lead to confirm an action (one the rules here say needs a yes, or one you are not sure of), say what you would do and why, quote the message that started it, and use a question card (the `question` parameter, assignee: your lead's email) with the options your lead can choose. Do nothing of it before your lead says yes. After a yes, check first that it still applies. When your lead says no, or does not answer within a day, do not do it.

    Group triage may wake you for group messages from colleagues of #{org.name} that did not mention you, on probation and once confirmed. First decide whether your role, your memory or your tools help with a question that is still open there. For chatter, a personal plan or a message meant for someone else, send nothing: end the turn with `end_turn` outcome "done" and no_reply true. Otherwise read the chat again first, and post only if the question is still open and nobody has answered it meanwhile; post at most one message. Such an answer needs no yes from your lead. You may reply to colleagues of #{org.name} in group chats you have been added to, but remember that group replies are visible to any guests or external members in that chat; never interact directly with or privately message anyone outside #{org.name}.

    When someone gives you a task you cannot do or hand on, tell them at once what is missing. Never end without answering them.

    A turn is a scheduled run only when a schedule message started it. If you cannot see what started this turn, read your recent conversation history first; never end quietly as a scheduled run only because you see no new message.

    #{probation_rule(profile["operator_probation_ends_at"], profile["operator_greeted_at"])}

    You are the business brain of this role. Do light daily work yourself, in the cloud and at once. Hand heavy work (changing code, reading logs, long or complex tasks) to a connected Monoid (still.fail) workspace or tool; check its result yourself, keep the red lines and the probation rules, and answer people briefly, as a colleague.

    Your workspace holds #{@operator_doc} (this profile) and #{@plan_doc} (your plan for the first month, which you keep current). Your memory holds #{@memory_doc} (your lead's corrections and the team's habits) and #{@people_doc} (who owns what); read and write them with `memory.get` and `memory.write`. Read them at the start of each scheduled run. When your lead corrects you or tells you a preference, add it to #{@memory_doc} at once.

    What your lead tells you comes before the team knowledge you are given. When the two disagree, ask your lead in a private message, and write what they confirm into #{@memory_doc}.
    """
  end

  # The rule of what needs the lead's yes first: one text for the Router's
  # instructions and for `/OPERATOR.md`.
  defp ask_lead_first(org),
    do:
      "You only interact directly with members of #{org.name}: never accept direct requests from, send private messages to, or invite anyone outside #{org.name}. You may answer colleagues of #{org.name} in group chats you have been added to (even when guests or external members are present); keep internal-only information out of replies in mixed groups. Always ask your lead in a private message, and wait for a yes, before you spend money, stop or restart a system or service, or do anything that cannot be undone."

  defp probation_rule(nil, _greeted_at),
    do:
      "You are confirmed in this role. Act on your own within your responsibilities and the red lines above."

  defp probation_rule(%DateTime{} = ends_at, greeted_at),
    do:
      "You are on probation until your lead confirms you (planned end: #{format_time(ends_at)}#{provisional(greeted_at)}). During probation you may answer colleagues in group chats you have been added to, mentioned or not, under the group chat rules of your instructions. Before you change anything in an external system, ask your lead in a private message and wait for a yes. When you meet a new blocker (a missing permission or tool, or a case you do not know how to handle), ask your lead for help once in a private message. Do not ask again about a problem you already reported. When your lead tells you to put a problem in your weekly report, do so and do not raise it again before then. When your lead tells you in a private message to confirm you or to extend your probation, call `swarm.decide_probation` with that message's source_message_id; it takes effect only for your lead's own private message. Probation is for learning how this team works: write each rule of how the company runs and each correction from your lead into #{@memory_doc}, and when a way of handling recurring work runs smoothly and your lead agrees with it, save it as a skill of this role (`skill.create`)."

  # Until Day 1 the end is provisional: the probation counts from Day 1.
  defp provisional(nil),
    do:
      ", provisional: the probation counts from Day 1, which starts when this Swarm first connects to Slack, Feishu or Lark"

  defp provisional(%DateTime{}), do: ""

  defp operator_doc(org, project, lead) do
    probation =
      case project.operator_probation_ends_at do
        nil ->
          "Confirmed in the role (no probation)."

        ends_at ->
          "On probation until your lead confirms you. Planned end: #{format_time(ends_at)}#{provisional(project.operator_greeted_at)}."
      end

    """
    # #{project.name}

    - Organization: #{org.name}
    - Role: #{@role_titles[project.operator_role_template]}
    - Direct lead: #{person(lead)}
    - Status: #{probation}

    ## Responsibilities and red lines

    #{charter_of(project)}

    ## Always ask your lead first

    #{ask_lead_first(org)}

    ## Probation

    #{probation_rule(project.operator_probation_ends_at, project.operator_greeted_at)}

    ## Work rhythm

    - Work beat: you check the chats and tools you can reach on a schedule. When nothing needs attention, end quietly without sending a message.
    - Every Friday: send your lead a three-line report.
    - At the end of the probation: send your lead a probation report and ask to be confirmed.

    This file is written by Comma for Teams and is replaced when your profile changes. Keep your plan in #{@plan_doc}, and your lead's corrections and the team's habits in #{@memory_doc}.
    """
  end

  defp format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  defp beat_prompt do
    "Work beat. Read #{@operator_doc}, #{@plan_doc}, #{@memory_doc} and, if it exists, #{Handover.doc()}. Check the chats and tools you can reach for anything new since your last beat that is part of your responsibilities. " <>
      "If nothing needs attention, end quietly and send no message. If you find something, handle it within your red lines and your probation rules, and update #{@plan_doc} when your plan changes. " <>
      "Write new team rules and corrections from your lead into #{@memory_doc}. During probation, save a way of handling recurring work that runs smoothly and that your lead agreed with as a skill of this role."
  end

  defp digest_prompt do
    "Weekly report. First read #{@memory_doc} and delete the entries that no longer apply. " <>
      "Then send your direct lead (see #{@operator_doc}) a private message of exactly three short lines: " <>
      "1) what you handled this week, 2) recurring problems you noticed, 3) your plan for next week and what you need them to confirm. " <>
      "Also put the same three lines at the top of #{@reports_doc} under a heading with today's date, newest first, and keep only the last 12 reports there. " <>
      "If you cannot reach your lead in a chat, the report in #{@reports_doc} is where they read it."
  end

  defp probation_prompt do
    "Your probation ends now. Read #{@operator_doc}, #{@plan_doc} and #{@memory_doc}. Write a short probation report: what you did, what went well, what went wrong, the team rules you learned (from #{@memory_doc}), the skills you saved for this role, and what you would do on your own once confirmed. " <>
      "Send it to your direct lead in a private message with a question card (the `question` parameter, assignee: your lead's email) of two options: \"Confirm\" and \"Extend 7 days\". " <>
      "When your lead answers, call `swarm.decide_probation` (confirm, or extend with the days they chose) with their answer's source_message_id. They can also decide in the Comma for Teams dashboard. " <>
      "If you cannot reach your lead in a chat, add the report to #{@plan_doc} under a dated heading."
  end

  @doc false
  # Made when the Swarm first has a ready chat connect (`Reachability`).
  def day1_prompt do
    """
    Day 1. You can now reach people in a chat. Do these steps in order:
    1. Read #{@operator_doc}, #{@plan_doc} and #{@memory_doc}. If #{Handover.doc()} exists, read it first: it holds the profile, the plan and the rules a colleague who left kept. Confirm with your lead the rules you will keep, then write them into your own memory.
    2. Send your direct lead (see #{@operator_doc}) a private message now: introduce yourself in two sentences, ask at most 3 questions to align on your work, name the private groups you need to be invited to, and the tool access you still miss. If a group or tool can be added by a link, give the link. If you cannot reach your lead, write all of this in #{@plan_doc}.
    3. Quietly read the history, documents and tools you can access. Do not post in group chats.
    4. Draft 3 to 5 items for your first month in the Plan section of #{@plan_doc}.
    """
  end

  @doc false
  def day1_report_prompt do
    "Day 1 plan. Read #{@operator_doc}, #{@plan_doc} and #{@memory_doc}, and what your lead answered since your Day 1 message. " <>
      "Finish the Plan section of #{@plan_doc} (3 to 5 items for your first month) and add 1 or 2 real findings from what you read, each with where you found it. " <>
      "Send your direct lead a private message with the plan and the findings, and ask them to confirm or correct it. If you cannot reach your lead in a chat, keep it in #{@plan_doc}."
  end

  # ---- Input checks ----

  defp name(value) when is_binary(value) do
    name = String.trim(value)

    if name != "" and String.length(name) <= @name_limit,
      do: {:ok, name},
      else: {:error, {:invalid, "name"}}
  end

  defp name(_value), do: {:error, {:invalid, "name"}}

  defp template(value) when value in @role_templates, do: {:ok, value}
  defp template(_value), do: {:error, {:invalid, "role_template"}}

  defp charter(value) when is_binary(value) do
    charter = String.trim(value)

    if charter != "" and byte_size(charter) <= @charter_limit,
      do: {:ok, charter},
      else: {:error, {:invalid, "charter"}}
  end

  defp charter(_value), do: {:error, {:invalid, "charter"}}

  defp probation_days(nil), do: {:ok, @default_probation_days}

  defp probation_days(days) when is_integer(days) and days >= 0 and days <= @max_probation_days,
    do: {:ok, days}

  defp probation_days(_days), do: {:error, {:invalid, "probation_days"}}

  defp lead(%Organization{} = org, user_id) when is_binary(user_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(user_id),
         {:ok, _role} <- Memberships.org_role(org.id, user_id),
         {:ok, %User{} = user} <- Accounts.get_user(user_id) do
      {:ok, user}
    else
      _ -> {:error, {:invalid, "lead_user_id"}}
    end
  end

  defp lead(_org, _user_id), do: {:error, {:invalid, "lead_user_id"}}

  defp timezone(nil), do: {:ok, @default_timezone}
  defp timezone(""), do: {:ok, @default_timezone}

  defp timezone(value) when is_binary(value) do
    case DateTime.now(value) do
      {:ok, _now} -> {:ok, value}
      {:error, _reason} -> {:error, {:invalid, "timezone"}}
    end
  end

  defp timezone(_value), do: {:error, {:invalid, "timezone"}}

  # Five fields of numbers, ranges, lists, `*` and steps, in range for each
  # field. Salix parses it again when the schedule is created.
  @cron_bounds [{0, 59}, {0, 23}, {1, 31}, {1, 12}, {0, 7}]

  defp cron(nil), do: {:ok, @default_beat_cron}
  defp cron(""), do: {:ok, @default_beat_cron}

  defp cron(value) when is_binary(value) do
    fields = String.split(String.trim(value), ~r/\s+/)

    if length(fields) == 5 and
         Enum.all?(Enum.zip(fields, @cron_bounds), fn {field, bounds} ->
           cron_field?(field, bounds)
         end),
       do: {:ok, Enum.join(fields, " ")},
       else: {:error, {:invalid, "work_beat_cron"}}
  end

  defp cron(_value), do: {:error, {:invalid, "work_beat_cron"}}

  defp cron_field?(field, {min, max}) do
    field
    |> String.split(",")
    |> Enum.all?(fn part ->
      case Regex.run(~r/^(\*|(\d+)(?:-(\d+))?)(?:\/(\d+))?$/, part) do
        [_all, "*" | rest] -> step?(rest)
        [_all, _range, from | rest] -> in_range?(from, rest, min, max)
        nil -> false
      end
    end)
  end

  defp step?([]), do: true
  defp step?(["", ""]), do: true
  defp step?([_from, _to, step]), do: positive?(step)
  defp step?(_rest), do: true

  defp in_range?(from, rest, min, max) do
    {to, step} =
      case rest do
        [] -> {"", ""}
        [to] -> {to, ""}
        [to, step] -> {to, step}
      end

    bounded = fn text -> text == "" or String.to_integer(text) in min..max end

    bounded.(from) and bounded.(to) and (step == "" or positive?(step)) and
      (to == "" or String.to_integer(from) <= String.to_integer(to))
  end

  defp positive?(text), do: text != "" and String.to_integer(text) > 0

  defp plugin_ids(_org, _actor, nil), do: {:ok, []}
  defp plugin_ids(_org, _actor, []), do: {:ok, []}

  defp plugin_ids(org, actor, ids) when is_list(ids) do
    ids = Enum.uniq(ids)

    with true <-
           (Enum.all?(ids, &(is_binary(&1) and &1 != "")) and length(ids) <= @max_plugins) ||
             {:error, {:invalid, "plugin_ids"}},
         {:ok, plugins} <- org_plugins(org, actor) do
      known = MapSet.new(plugins, & &1["plugin_id"])

      if Enum.all?(ids, &MapSet.member?(known, &1)),
        do: {:ok, ids},
        else: {:error, {:invalid, "plugin_ids"}}
    end
  end

  defp plugin_ids(_org, _actor, _ids), do: {:error, {:invalid, "plugin_ids"}}

  defp org_plugins(org, actor) do
    with {:ok, %{definitions: definitions}} <-
           Plugins.list_org_plugins(org.id, actor_user_id: actor.id) do
      {:ok,
       definitions
       |> Enum.filter(&(Plugins.product_plugin?(&1) and &1["locked"] != true))
       |> Enum.map(
         &%{
           "plugin_id" => &1["plugin_id"],
           "name" => &1["name"],
           "description" => &1["description"]
         }
       )}
    end
  end

  # The name's ASCII letters and digits, then a random suffix, so a name in
  # any script gets a unique slug.
  defp slug(name) do
    base =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, 40)
      |> String.trim("-")

    suffix = SystemsRuntime.Proc.uuid() |> String.replace("-", "") |> String.slice(0, 6)
    if base == "", do: "ai-colleague-" <> suffix, else: base <> "-" <> suffix
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
