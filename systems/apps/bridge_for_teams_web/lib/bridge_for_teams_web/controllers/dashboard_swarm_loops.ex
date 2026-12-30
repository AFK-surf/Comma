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

  alias BridgeForTeams.{Loops, Observability, PresetReflectionLoops, WorkVisibility}
  alias BridgeForTeamsWeb.Dashboard.SchedulePresentation

  @doc "Missing built-in preset Loops for a Swarm admin (empty for members or when Loops failed)."
  def missing_presets(org, project, role, loops_status, opts \\ [])

  def missing_presets(org, project, "admin", loops_status, opts) do
    org
    |> PresetReflectionLoops.missing_presets(project, loops_status, opts)
    |> Enum.map(fn preset ->
      %{
        "key" => preset.key,
        "name" => preset.name,
        "recurrence" => trigger_label(%{"trigger" => preset.trigger}),
        "project" => project.id,
        "swarm_name" => project.name
      }
    end)
  end

  def missing_presets(_org, _project, _role, _loops_status, _opts), do: []

  @doc "Restore one missing built-in preset Loop for a Swarm admin."
  def restore_preset(org, user, project, role, preset_key) do
    if role == "admin" do
      case PresetReflectionLoops.restore_preset(org, project, preset_key, audit_opts(user)) do
        {:ok, reply} -> {:ok, reply}
        {:error, reason} -> restore_error(reason)
      end
    else
      record_denied(org, user, project, PresetReflectionLoops.restore_audit_action(), preset_key)
      {:error, 403, "forbidden", gettext("Only Agent Swarm admins can manage Loops."), %{}}
    end
  end

  defp restore_error(:not_found),
    do: {:error, 404, "preset_not_found", gettext("That built-in schedule does not exist."), %{}}

  defp restore_error(:already_exists),
    do:
      {:error, 409, "preset_already_exists",
       gettext("This built-in schedule is already present."), %{}}

  defp restore_error(:in_progress),
    do:
      {:error, 409, "preset_in_progress",
       gettext("This built-in schedule is currently being created. Try again in a moment."), %{}}

  defp restore_error(:preset_disabled),
    do:
      {:error, 409, "preset_disabled",
       gettext("Built-in reflection schedules are currently disabled."), %{}}

  defp restore_error(:ineligible_project),
    do:
      {:error, 409, "preset_ineligible",
       gettext("This Agent Swarm is not eligible for this built-in schedule."), %{}}

  defp restore_error(:billing_unavailable),
    do:
      {:error, 503, "billing_unavailable",
       gettext("Could not verify billing status. Try again in a moment."), %{}}

  defp restore_error({:billing_blocked, _reason}),
    do:
      {:error, 402, "billing_required",
       gettext("An active plan is required to restore this built-in schedule."), %{}}

  defp restore_error(:quota),
    do:
      conflict(gettext("The limit of active Loops is reached. Pause or end another Loop first."))

  defp restore_error({:quota, _scope, _max}),
    do:
      conflict(gettext("The limit of active Loops is reached. Pause or end another Loop first."))

  defp restore_error(_reason),
    do: {:error, 503, "write_failed", gettext("Could not restore the built-in schedule."), %{}}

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

  @doc "Update the timed trigger of one Loop."
  def update_trigger(org, user, project, role, loop_id, params) when is_map(params) do
    if role == "admin" do
      with {:ok, trigger_attrs} <- parse_loop_trigger(params) do
        case Loops.update_project_loop_trigger(project, loop_id, trigger_attrs, audit_opts(user)) do
          :ok -> {:ok, %{"status" => "ok"}}
          {:error, reason} -> manage_error(reason)
        end
      end
    else
      record_denied(org, user, project, Loops.audit_action(:update_trigger), loop_id)
      {:error, 403, "forbidden", gettext("Only Agent Swarm admins can manage Loops."), %{}}
    end
  end

  defp parse_loop_trigger(%{"mode" => "once"}),
    do:
      {:error, 422, "invalid_schedule",
       gettext("Loops repeat on an interval or cron schedule and cannot run once."), %{}}

  defp parse_loop_trigger(params) do
    form =
      params
      |> Map.take(~w(mode interval_value interval_unit cron timezone))
      |> Map.new(fn {key, value} -> {key, if(is_binary(value), do: value, else: "")} end)

    case SchedulePresentation.to_recurrence(form) do
      {:ok, %{"interval_minutes" => minutes}} when minutes in 5..1440 ->
        {:ok, %{"every_minutes" => minutes}}

      {:ok, %{"interval_minutes" => _minutes}} ->
        {:error, 422, "invalid_schedule",
         gettext("Loop intervals must be between 5 minutes and 24 hours."), %{}}

      {:ok, %{"cron" => cron, "timezone" => timezone}} ->
        case DateTime.now(timezone) do
          {:ok, _} ->
            {:ok, %{"cron" => cron, "timezone" => timezone}}

          {:error, _} ->
            {:error, 422, "invalid_schedule", gettext("Pick a valid time zone."), %{}}
        end

      {:error, _reason} ->
        {:error, 422, "invalid_schedule", gettext("Set a valid schedule."), %{}}
    end
  end

  defp manage_error(:not_found),
    do: {:error, 404, "loop_not_found", gettext("That Loop no longer exists."), %{}}

  defp manage_error(:no_timed_trigger),
    do:
      {:error, 422, "invalid_schedule", gettext("This Loop is not driven by a timed schedule."),
       %{}}

  defp manage_error({:invalid, "every_minutes"}),
    do:
      {:error, 422, "invalid_schedule",
       gettext("Loop intervals must be between 5 minutes and 24 hours."), %{}}

  defp manage_error({:invalid, _field}),
    do: {:error, 422, "invalid_schedule", gettext("Set a valid schedule."), %{}}

  defp manage_error({:missing, _field}),
    do: {:error, 422, "invalid_schedule", gettext("Set a valid schedule."), %{}}

  defp manage_error({:not_active, "ended"}),
    do: conflict(gettext("This Loop has ended."))

  defp manage_error({:not_active, _status}),
    do: conflict(gettext("This Loop has not started yet."))

  defp manage_error(:already_active),
    do: conflict(gettext("This Loop is already running."))

  defp manage_error(:agent_archived),
    do: conflict(gettext("The agent of this Loop is archived. Restore the agent to resume it."))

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
    status = loop_status(loop)
    task = text(loop["task_conversation_id"])

    %{
      "id" => loop["loop_id"],
      "type" => "loop",
      "target" => if(task, do: "task", else: "agent"),
      "agent_name" => text(loop["agent_name"]),
      "task_title" => task && titles[task],
      "prompt" => text(loop["name"]),
      "recurrence" => trigger_label(loop),
      "form" => loop_form(loop),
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
      "actions" => actions(loop["status"], loop["paused_by"]),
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

  defp loop_form(%{"trigger" => %{"every_minutes" => minutes}})
       when is_integer(minutes) and minutes > 0,
       do: SchedulePresentation.form_values(%{"interval_minutes" => minutes})

  defp loop_form(%{"trigger" => %{"cron" => cron} = trigger})
       when is_binary(cron) and cron != "",
       do:
         SchedulePresentation.form_values(%{
           "cron" => cron,
           "timezone" => trigger["timezone"] || "UTC"
         })

  defp loop_form(_loop), do: nil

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
