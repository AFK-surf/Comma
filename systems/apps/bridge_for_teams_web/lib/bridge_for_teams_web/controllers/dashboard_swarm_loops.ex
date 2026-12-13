defmodule BridgeForTeamsWeb.DashboardSwarmLoops do
  @moduledoc """
  The Background Loops in the Agent Swarm Scheduled view
  (`BridgeForTeams.Loops`): Loop Tasks, the agents' own Loops and product
  watches, listed with the schedules (`DashboardSwarmTasks.schedules/4`)
  as rows of the same shape (`public_loop/5`) under the same visibility
  rule (`BridgeForTeams.WorkVisibility`).

  Only swarm admins pause, resume or end a Loop; a member's attempt is
  refused with a denied audit entry, like a schedule delete.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.{Loops, Observability, WorkVisibility}
  alias BridgeForTeamsWeb.Dashboard.SchedulePresentation

  @doc "Pause, resume or end (`action`) one Loop."
  def manage(org, user, project, role, loop_id, action) when action in [:pause, :resume, :end] do
    if role == "admin" do
      case Loops.manage_project_loop(project, loop_id, action, audit_opts(user)) do
        :ok -> {:ok, %{"status" => "ok"}}
        {:error, reason} -> manage_error(reason)
      end
    else
      record_denied(org, user, project, Loops.audit_action(action), loop_id)
      {:error, 403, "forbidden", gettext("Only Agent Swarm admins can manage Loops."), %{}}
    end
  end

  defp manage_error(:not_found),
    do: {:error, 404, "loop_not_found", gettext("That Loop no longer exists."), %{}}

  defp manage_error({:not_active, "ended"}),
    do: conflict(gettext("This Loop has ended."))

  defp manage_error({:not_active, _status}),
    do: conflict(gettext("This Loop has not started yet."))

  defp manage_error(:already_active),
    do: conflict(gettext("This Loop is already running."))

  defp manage_error(:agent_archived),
    do: conflict(gettext("The agent of this Loop is archived. Restore the agent to resume it."))

  defp manage_error(:operator_paused),
    do:
      {:error, 409, "operator_paused",
       gettext("This AI colleague is paused. Resume the colleague first to resume its Loops."),
       %{}}

  defp manage_error({:quota, _scope, _max}),
    do:
      conflict(gettext("The limit of active Loops is reached. Pause or end another Loop first."))

  defp manage_error(_reason),
    do: {:error, 503, "write_failed", gettext("Could not update the Loop."), %{}}

  defp conflict(message), do: {:error, 409, "loop_conflict", message, %{}}

  @doc """
  A Loop as a row of the Scheduled view, shaped like a schedule row
  (`DashboardSwarmTasks.schedules/4`): `type` `"loop"`, its trigger as the
  recurrence, its name as the text, its runs and limits, and the writes its
  state allows (`actions`). A Task Loop is the organization's like its Task;
  a product watch is its person's; an agent's own Loop takes its kind from
  the chat it was asked in (`BridgeForTeams.WorkVisibility`).
  """
  def public_loop(loop, org, project, creators, titles) do
    raw_status = loop_status(loop)
    operator_paused? = not is_nil(project.operator_paused_at)
    paused_by_operator? = operator_paused? and raw_status == "active"
    status = if paused_by_operator?, do: "paused", else: raw_status
    task = text(loop["task_conversation_id"])
    allowed_actions = actions(loop["status"], loop["paused_by"])

    %{
      "id" => loop["loop_id"],
      "type" => "loop",
      "target" => if(task, do: "task", else: "agent"),
      "agent_name" => text(loop["agent_name"]),
      "task_title" => task && titles[task],
      "prompt" => text(loop["name"]),
      "recurrence" => trigger_label(loop),
      "once" => false,
      "source" => "loop",
      "kind" => kind(loop),
      "created_in" => created_in(loop["origin_chat"]),
      "deliver_to" => nil,
      "private" => false,
      "creator" => WorkVisibility.public_creator(loop["creator"], creators),
      "status" => status,
      "run_count" => loop["run_count"] || 0,
      "max_runs" => loop["max_runs"],
      "next_run_at" => if(status == "active", do: iso_timestamp(loop["next_run_at"])),
      "last_run_at" => iso_timestamp(loop["last_run_at"]),
      "last_outcome" => nil,
      "actions" =>
        if(operator_paused?,
          do: Enum.filter(allowed_actions, &(&1 == "end")),
          else: allowed_actions
        ),
      "href" =>
        if(task,
          do: "/orgs/#{org.slug}/projects/#{project.id}/tasks/#{task}",
          else:
            loop["bft_agent_id"] &&
              "/orgs/#{org.slug}/projects/#{project.id}/agents/#{loop["bft_agent_id"]}"
        )
    }
  end

  @doc "A Loop's kind under `BridgeForTeams.WorkVisibility`."
  def kind(%{"kind" => "task"}), do: "enterprise"
  def kind(%{"kind" => "proactive"}), do: "personal"
  def kind(loop), do: WorkVisibility.kind("loop", loop["origin_chat"])

  defp loop_status(%{"status" => "paused", "paused_by" => "archive"}), do: "archived"

  defp loop_status(%{"status" => status}) when status in ~w(active paused pending failed ended),
    do: status

  defp loop_status(_loop), do: "ended"

  # Chat ids and names stay out of dashboard answers.
  defp created_in(%{"provider" => provider} = chat),
    do: %{"provider" => provider, "private" => chat["private"]}

  defp created_in(_chat), do: nil

  defp trigger_label(loop) do
    case trigger(loop) do
      %{"label" => label} when is_binary(label) -> label
      _none -> gettext("When its program decides")
    end
  end

  # What a Loop declares it runs on: a timed trigger (localized like a
  # schedule's recurrence), an events description, a product event, or
  # nothing the server knows of (the program decides).
  defp trigger(%{"trigger" => %{"every_minutes" => minutes}}) when is_integer(minutes),
    do: %{
      "kind" => "timed",
      "label" => SchedulePresentation.recurrence(%{"interval_minutes" => minutes})
    }

  defp trigger(%{"trigger" => %{"cron" => cron} = trigger}) when is_binary(cron),
    do: %{
      "kind" => "timed",
      "label" =>
        SchedulePresentation.recurrence(%{"cron" => cron, "timezone" => trigger["timezone"]})
    }

  defp trigger(%{"trigger" => %{"events" => events}}) when is_binary(events),
    do: %{"kind" => "events", "label" => text(events)}

  defp trigger(%{"product_event" => event}) when is_binary(event),
    do: %{"kind" => "events", "label" => event}

  defp trigger(_loop), do: %{"kind" => "none", "label" => nil}

  # The writes the Loop's state allows (`SalixAgent.Loops`): pause a running
  # Loop, resume a paused or failed one unless its agent is archived, end
  # any Loop that has not ended.
  defp actions("active", _paused_by), do: ["pause", "end"]
  defp actions("paused", "archive"), do: ["end"]
  defp actions(status, _paused_by) when status in ["paused", "failed"], do: ["resume", "end"]
  defp actions("pending", _paused_by), do: ["end"]
  defp actions(_status, _paused_by), do: []

  defp record_denied(org, user, project, action, loop_id) do
    _ =
      Observability.record_write_attempt(%{
        org_id: org.id,
        actor_user_id: user.id,
        actor_label: actor_label(user),
        action: action,
        resource_type: "project_loop",
        resource_label: project.name,
        result: "denied",
        reason: :forbidden,
        request_id: SystemsRuntime.Proc.uuid(),
        surface: "loop",
        metadata: %{
          "project_id" => project.id,
          "salix_group_id" => project.salix_group_id,
          "surface" => "loop",
          "loop_id_configured" => not is_nil(text(loop_id))
        }
      })

    :ok
  end

  defp audit_opts(user),
    do: [
      actor_user_id: user.id,
      actor_label: actor_label(user),
      request_id: SystemsRuntime.Proc.uuid()
    ]

  defp actor_label(user), do: text(user.email) || text(user.name) || user.id

  # Salix Loop times are unix milliseconds.
  defp iso_timestamp(value) when is_integer(value) do
    case DateTime.from_unix(value, :millisecond) do
      {:ok, datetime} -> DateTime.to_iso8601(datetime)
      _ -> nil
    end
  end

  defp iso_timestamp(_value), do: nil

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_value), do: nil
end
