defmodule BridgeForTeams.Operators.Reachability do
  @moduledoc """
  An AI colleague's Day 1 starts when its Swarm first has a ready chat
  connect (a connected Slack, Feishu or Lark app), not when its lead is
  reached; Day 1 then tries a private message to the lead.

  A hired Swarm has no chat connect yet. Its first Slack, Feishu or Lark
  connect that is ready (`connect_ready/2`) enqueues one `"bootstrap_operator"`
  row in mode `"reachable"`. When the row applies, it first sets
  `projects.operator_greeted_at` once (`start/2`), which also starts the
  probation from then (its end becomes that time plus the probation days),
  and last makes two one-shot Router schedules timed from it (`greet/2`): `"day1"` at once (it tries a private message to
  the lead) and `"day1_report"` eight hours later (the first-month plan and one
  or two real findings). The times come from the stored column, so a second
  connect, a resync, a verify row or a replayed row makes the same
  occurrences (`Operators.one_shot_due?/2`): a Router session accepts one
  once, and a session the Router changed to while a late remake lands may
  accept it again. Every bootstrap row also checks a
  Swarm not greeted yet (`ready_connect?/1`), so a lost connect event or a
  Swarm made an Operator with a connect still starts Day 1. These three providers can find the lead
  by email (`SalixIM.ConnectPeople.user_id_for_email/2`); another provider's
  connect does not start Day 1.

  A Slack connect is ready when its OAuth install completes in Salix
  (`Salix.Bindings.Operators.connect_ready/3`); a Feishu or Lark connect is
  ready when CFT connects it (`BridgeForTeams.ProjectIMConnects`). A Swarm
  made an Operator that has such a connect already starts Day 1 with its
  bootstrap row (`ready_connect?/1`).
  """

  import Ecto.Query

  alias BridgeForTeams.{Operators, Repo}
  alias BridgeForTeams.Schema.{Organization, Project}

  @providers ~w(slack feishu lark)
  @day1_delay_ms 15_000
  @report_after_ms 8 * 3_600_000

  @doc """
  A connect of `project` can now reach people. Enqueues one `"reachable"`
  row for an Operator not greeted yet; `:ok` in every other case.
  """
  @spec connect_ready(Project.t(), String.t()) :: :ok | {:error, term()}
  def connect_ready(%Project{} = project, provider) when provider in @providers do
    project = Repo.get(Project, project.id)

    if (project && Operators.operator?(project)) and is_nil(project.operator_greeted_at) and
         is_nil(project.archived_at) do
      Operators.enqueue_reachable(project)
    else
      :ok
    end
  end

  def connect_ready(_project, _provider), do: :ok

  @doc "As `connect_ready/2`, for the Swarm of Salix Group `group_id` in tenant `tenant_id`."
  @spec connect_ready(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def connect_ready(tenant_id, group_id, provider)
      when is_binary(tenant_id) and is_binary(group_id) do
    from(p in Project,
      join: o in Organization,
      on: o.id == p.org_id,
      where: p.salix_group_id == ^group_id and o.salix_tenant_id == ^tenant_id,
      limit: 1
    )
    |> Repo.one()
    |> case do
      %Project{} = project -> connect_ready(project, provider)
      nil -> :ok
    end
  end

  def connect_ready(_tenant_id, _group_id, _provider), do: :ok

  @doc """
  Whether the Swarm's Group has a ready chat connect already (an existing
  Swarm made an Operator): an enabled Feishu or Lark connect, or
  a Slack connect whose install completed.
  """
  @spec ready_connect?(Project.t()) :: {:ok, boolean()} | {:error, term()}
  def ready_connect?(%Project{salix_group_id: group_id}) when is_binary(group_id) do
    case BridgeForTeams.Salix.Client.impl().list_group_im_connects(group_id, nil) do
      {:ok, connects} when is_list(connects) -> {:ok, Enum.any?(connects, &ready?/1)}
      {:error, reason} -> {:error, {:transient, reason}}
    end
  end

  def ready_connect?(_project), do: {:ok, false}

  @doc """
  Whether one Salix IM connect can start Day 1: not disabled, and a Feishu or
  Lark connect, or a Slack connect whose install completed.
  """
  @spec ready?(map()) :: boolean()
  def ready?(%{"disabled_at" => disabled}) when disabled not in [nil, "", 0], do: false

  def ready?(%{"provider" => "slack"} = connect),
    do: connect["oauth_completed_at"] not in [nil, "", 0]

  def ready?(%{"provider" => provider}) when provider in ["feishu", "lark"], do: true
  def ready?(_connect), do: false

  @doc """
  Starts Day 1 of `project`, once: one statement, in a short transaction,
  sets `operator_greeted_at` for a Swarm that is still an Operator, not
  archived and not greeted yet, and moves a running probation's end to that
  time plus `operator_probation_days` (the end set at hire or by a change
  before Day 1 is provisional). Only the first row wins; another row, a
  replay included, changes nothing. When the winning statement sets the end
  of a running probation (also one equal to the end before), `moved` (given
  the row as written) runs in the same transaction, and its error rolls the
  start back.
  """
  @spec start(Project.t(), (Project.t() -> :ok | {:error, term()})) :: :ok | {:error, term()}
  def start(%Project{} = project, moved) do
    now = SystemsClock.utc_now()

    started =
      from(p in Project,
        where:
          p.id == ^project.id and is_nil(p.operator_greeted_at) and is_nil(p.archived_at) and
            not is_nil(p.operator_role_template),
        select: p,
        update: [
          set: [
            operator_greeted_at: ^now,
            operator_probation_ends_at:
              fragment(
                "CASE WHEN ? IS NULL THEN NULL ELSE ?::timestamp + make_interval(days => ?) END",
                p.operator_probation_ends_at,
                ^now,
                p.operator_probation_days
              )
          ]
        ]
      )

    Repo.transaction(fn ->
      case Repo.update_all(started, []) do
        {1, [%Project{operator_probation_ends_at: %DateTime{}} = row]} ->
          with {:error, reason} <- moved.(row), do: Repo.rollback(reason)

        {_count, _rows} ->
          :ok
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Makes Day 1 and its report with `create` (a function of the kind, the run
  time in ms and the prompt) for a Swarm that `start/2` started. Both
  schedules' times are derived from the stored `operator_greeted_at`, so
  every row (a replay, a verify row, two rows at once) names the same two
  occurrences. `create` makes one only while it is due and never ran.
  """
  @spec greet(Project.t(), (String.t(), integer(), String.t() -> :ok | {:error, term()})) ::
          :ok | {:error, term()}
  def greet(%Project{operator_greeted_at: %DateTime{} = greeted_at}, create) do
    day1_at = DateTime.to_unix(greeted_at, :millisecond) + @day1_delay_ms

    with :ok <- create.("day1", day1_at, Operators.day1_prompt()) do
      create.("day1_report", day1_at + @report_after_ms, Operators.day1_report_prompt())
    end
  end

  @doc "When the last of the two occurrences `greet/2` makes is due, in ms."
  @spec last_run_at(DateTime.t()) :: integer()
  def last_run_at(%DateTime{} = greeted_at),
    do: DateTime.to_unix(greeted_at, :millisecond) + @day1_delay_ms + @report_after_ms
end
