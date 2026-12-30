defmodule BridgeForTeamsWeb.DashboardSwarmTasks do
  @moduledoc """
  Builds the Agent Swarm Tasks page payloads and applies its writes for
  `DashboardAPIController`.

  Tasks are Salix conversations of the swarm's group, read one page of
  100 at a time, most recently updated first; `next_cursor` continues the
  list. Search and the status filter run in the browser over the pages
  loaded so far. When Salix is down, the first page answers
  `status: "unavailable"`; a later page answers 503 so the browser keeps its
  cursor, and a stale or malformed cursor answers 422.

  A new Task goes to the swarm's Task agent through its Router
  (`BridgeForTeams.Conversations.create_project_task_conversation/4`). The
  New task form chooses where it runs and its model from `targets/3`: inside
  Salix, the swarm's Cloud VM while it is on, or a connected station that
  takes Tasks, with the swarm's default place and default Task model marked.

  The Scheduled view lists every schedule of the swarm, one-shot reminders
  included: one owner-filtered Salix read, cut to 200 rows. Each row says
  where it came from (a chat, a Task, meeting preparation or the dashboard),
  who made it, when it fires next and whether it is paused. A Task's
  schedule is edited in task detail; here swarm admins pause, resume and
  delete agent schedules and delete Task schedules.

  Every swarm member reads and creates Tasks, on any place of the swarm; only
  swarm admins pause, resume or delete schedules. A refused write records a denied audit
  entry, as the LiveView page did.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  import Ecto.Query, only: [from: 2]

  alias BridgeForTeams.{
    Agents,
    Conversations,
    Loops,
    Models,
    Observability,
    Projects,
    Repo,
    Schedules,
    WorkVisibility
  }

  alias BridgeForTeams.Ports.CommaTeamWorkspace
  alias BridgeForTeams.Schema.{OrgMembership, User}
  alias BridgeForTeamsWeb.Dashboard.SchedulePresentation
  alias BridgeForTeamsWeb.DashboardSwarmLoops
  alias BridgeForTeamsWeb.StationNotice

  @task_page 100
  @schedule_limit 200
  @task_roles ~w(admin user)
  @platform_task_model %{"kind" => "platform", "tier" => "worker"}

  @doc "One page of tasks."
  def page(org, project, role, params) do
    cursor = text(params["cursor"])

    case Conversations.page_project_conversations(project, limit: @task_page, cursor: cursor) do
      {:ok, page} ->
        origins = personal_origins(org, project, page.items)

        data = %{
          "project" => public_project(project, role),
          "tasks" => Enum.map(page.items, &public_task(&1, org, project, origins)),
          "next_cursor" => page.next_cursor,
          "status" => "ok"
        }

        {:ok, data}

      {:error, :invalid_cursor} ->
        invalid_cursor()

      {:error, {:bad_request, _reason}} ->
        invalid_cursor()

      # A later page that fails is not the end of the list: the client keeps
      # its cursor and offers a retry.
      {:error, _reason} when is_binary(cursor) ->
        {:error, 503, "runtime_unavailable",
         gettext("Could not load more tasks. Salix is unavailable — retry shortly."), %{}}

      {:error, _reason} ->
        {:ok,
         %{
           "project" => public_project(project, role),
           "tasks" => [],
           "next_cursor" => nil,
           "status" => "unavailable"
         }}
    end
  end

  defp invalid_cursor,
    do:
      {:error, 422, "invalid_cursor", gettext("This page of tasks is no longer available."), %{}}

  @doc """
  Create a Task with `title` and `content`; answers its detail address. It may
  name where it runs (`runs_on`) and its model (`model`), as `targets/3` lists
  them; without them the swarm's default place and default Task model apply.
  An `agent_id` is ignored: the swarm's Task agent runs every Task.
  """
  def create(org, user, project, role, params) do
    if role in @task_roles do
      with {:ok, attrs} <- task_attrs(params),
           {:ok, router} <- router(project),
           {:ok, %{"conversation_id" => id}} <-
             Conversations.create_project_task_conversation(
               project,
               router,
               attrs,
               audit_opts(user)
             ) do
        {:ok, %{"id" => id, "href" => task_href(org, project, id)}}
      else
        {:error, _status, _code, _message, _details} = error -> error
        {:error, reason} -> create_error(reason)
      end
    else
      record_denied(
        org,
        user,
        project,
        "project_conversation.created",
        "project_conversation",
        "conversation",
        %{}
      )

      forbidden(gettext("Only Agent Swarm members can create tasks."))
    end
  end

  defp task_attrs(params) do
    content = text(params["content"])

    cond do
      Map.has_key?(params, "requester_user_id") or Map.has_key?(params, "automatic_task_place") ->
        {:error, 422, "invalid_task",
         gettext("The Task requester comes from your signed-in session."), %{}}

      is_nil(content) ->
        message = gettext("Say what the task should do.")
        {:error, 422, "invalid_task", message, %{"fields" => %{"content" => [message]}}}

      not optional_object?(params["runs_on"]) or not optional_object?(params["model"]) ->
        {:error, 422, "invalid_place",
         gettext("Choose Salix, a sandbox, the Cloud VM or a station of this swarm."), %{}}

      true ->
        {:ok,
         %{"title" => text(params["title"]) || "", "content" => content}
         |> put_present("runs_on", params["runs_on"])
         |> put_present("model", params["model"])}
    end
  end

  defp optional_object?(value), do: is_nil(value) or is_map(value)

  defp router(project) do
    case Agents.current_router(project) do
      {:ok, router} -> {:ok, router}
      {:error, reason} when reason in [:unavailable, :timeout] -> {:error, :unavailable}
      {:error, _reason} -> {:error, :router_not_configured}
    end
  end

  # Salix refused the place or the model, or could not take the Task now. A
  # Salix node of the release before answers unavailable: the browser asks
  # again.
  defp create_error({:runs_on, reason, _source}), do: place_error(reason)

  defp create_error(:teams_subscription_required),
    do:
      {:error, 402, "teams_subscription_required",
       gettext("Renew the Teams subscription before creating a task."), %{}}

  defp create_error({:model, {kind, _models}}) when kind in [:not_on_station, :not_on_stillfail],
    do:
      {:error, 422, "invalid_model",
       gettext("That station has no profile with this model enabled. Choose another model."), %{}}

  defp create_error({:model, :model_not_allowed}),
    do:
      {:error, 422, "invalid_model",
       gettext("The organization does not allow this model. Choose another model."), %{}}

  defp create_error({:model, _reason}),
    do: {:error, 422, "invalid_model", gettext("Choose a model from the list."), %{}}

  defp create_error({:bad_request, _message}),
    do:
      {:error, 422, "task_refused",
       gettext("The station did not take the task. Check the station and try again."), %{}}

  defp create_error(reason)
       when reason in [:router_not_configured, :router_changed],
       do:
         {:error, 409, "router_not_configured",
          gettext("This Agent Swarm has no Router to create tasks yet."), %{}}

  defp create_error(_unavailable),
    do:
      {:error, 503, "runtime_unavailable",
       gettext("Could not create the task. Salix is unavailable — retry shortly."), %{}}

  defp place_error(:cloud_vm_disabled),
    do: {:error, 422, "cloud_vm_disabled", gettext("No Cloud VM is set up for this swarm."), %{}}

  defp place_error(:cloud_vm_retired),
    do:
      {:error, 422, "cloud_vm_retired",
       gettext("The Cloud VM is retired here: a sandbox takes its place."), %{}}

  defp place_error(:device_offline),
    do:
      {:error, 422, "station_offline",
       gettext("That station is not connected now. Choose another place."), %{}}

  defp place_error({reason, _info}) when reason in [:device_needs_station, :station_outdated],
    do: {:error, 422, Atom.to_string(reason), StationNotice.message(reason), %{}}

  defp place_error(_reason),
    do:
      {:error, 422, "invalid_place",
       gettext("Choose Salix, a sandbox, the Cloud VM or a station of this swarm."), %{}}

  @doc """
  The places and models the New task form offers. `places`: inside Salix
  (always), a sandbox of the Task's own where sandboxes are set up, the
  swarm's Cloud VM while it is on and not retired, and each connected station that takes
  Tasks, each with the models it runs per coding agent (`models`) and whether
  it is the swarm's default place (`default`). `models`: the models a Task
  inside Salix can choose (the platform model and the org's offered models),
  after the swarm's default Task model (key "").
  """
  def targets(org, project, role) do
    if role in @task_roles do
      {:ok, %{"stations" => stations, "cloud_vm" => cloud_vm, "sandbox" => sandbox}} =
        Agents.list_stations(project)

      default =
        case Projects.default_task_place(project) do
          {:ok, %{} = place} -> place
          _salix_or_unknown -> %{"kind" => "salix"}
        end

      places =
        [%{"id" => "salix", "kind" => "salix", "label" => gettext("Salix"), "models" => %{}}] ++
          if(sandbox["enabled"],
            do: [
              %{
                "id" => "sandbox",
                "kind" => "sandbox",
                "label" => gettext("A sandbox"),
                # A sandbox runs Codex or Claude Code on the runtime's default
                # model unless the Task names one.
                "models" => Map.new(SalixStore.StationRuntime.supported(), &{&1, []})
              }
            ],
            else: []
          ) ++
          if(cloud_vm["enabled"],
            do: [
              %{
                "id" => "cloud_vm",
                "kind" => "cloud_vm",
                "label" => gettext("The Cloud VM"),
                "models" => cloud_vm["task_models"]
              }
            ],
            else: []
          ) ++
          for station <- stations,
              station["station"] == "ready" and station["status"] == "connected" do
            %{
              "id" => station["device_id"],
              "kind" => "station",
              "device_id" => station["device_id"],
              "label" => device_label(station),
              "models" => station["task_models"]
            }
          end

      {:ok,
       %{
         "places" => Enum.map(places, &Map.put(&1, "default", default?(&1, default))),
         "models" => salix_models(org, project)
       }}
    else
      forbidden(gettext("Only Agent Swarm members can create tasks."))
    end
  end

  defp default?(%{"kind" => "station", "device_id" => id}, %{"kind" => "station"} = default),
    do: default["device_id"] == id

  defp default?(%{"kind" => kind}, %{"kind" => kind}), do: kind != "station"
  defp default?(_place, _default), do: false

  defp device_label(station) do
    name = text(station["name"]) || station["device_id"]
    if name == station["device_id"], do: name, else: "#{name} / #{station["device_id"]}"
  end

  # The swarm's default Task model first (key "": the Task names no model),
  # then the platform model and the org's offered models.
  defp salix_models(org, project) do
    served = Models.servable(org)
    offered = Models.offered(org, Models.catalog(), served, &paid_label/1)

    default_label =
      case Projects.default_task_model(project) do
        {:ok, nil} -> platform_label()
        {:ok, @platform_task_model} -> platform_label()
        {:ok, choice} -> Models.option(choice, offered, served)["label"]
        {:error, _reason} -> nil
      end

    default =
      %{
        "key" => "",
        "choice" => nil,
        "label" =>
          if(default_label,
            do: gettext("Swarm default (%{model})", model: default_label),
            else: gettext("Swarm default")
          )
      }

    platform = %{
      "key" => Models.key(@platform_task_model),
      "choice" => @platform_task_model,
      "label" => platform_label()
    }

    [default, platform] ++
      Enum.map(offered, &Map.take(&1, ~w(key choice label vendor)))
  end

  defp platform_label do
    case Models.platform_default("worker") do
      %{"label" => model} -> gettext("Platform model (%{model})", model: model)
      nil -> gettext("Platform model")
    end
  end

  defp paid_label(option),
    do: gettext("%{model} (pay-per-use)", model: option["label"])

  @doc """
  One page of the swarm's schedules and Background Loops in one list (agent
  and Task schedules, Loop Tasks, agents' own Loops and product watches), the
  next to run first and the rest after, #{@schedule_limit} at a time;
  `loops_status` says whether the Loops could be read;
  `next_cursor` reads the next page (`cursor`), `nil` on the last.

  Who reads what is `BridgeForTeams.WorkVisibility`: a swarm admin reads
  every schedule; a member reads the organization's and their own, and of
  another person's private one only that it is theirs. Rows a member reads
  as private come after all others on every page, so their place tells
  nothing of their time. A possible duplicate is another active agent
  schedule on the page the viewer reads that sends the same text to the
  same agent.
  """
  def schedules(org, user, project, role, cursor \\ nil, opts \\ []) do
    case Schedules.list_project_schedules(project) do
      {:ok, schedules} ->
        # Loops share the list; a Loop read that fails leaves the schedules.
        {loops, loops_status} =
          case Loops.list_project_loops(project) do
            {:ok, loops} -> {loops, "ok"}
            {:error, _reason} -> {[], "unavailable"}
          end

        viewer = WorkVisibility.viewer(org.id, user, role)
        offset = page_offset(cursor)

        items =
          Enum.map(
            schedules,
            &{:schedule, &1, &1["next_fire_at"], &1["ifc_creator"]}
          ) ++
            Enum.map(
              loops,
              &{:loop, &1, loop_next_run(&1), &1["creator"]}
            )

        # Ordered before the page is cut, privacy by stable ids alone: a row
        # whose maker is known only by email reads as private here and is
        # shown in full on its page.
        ordered =
          items
          |> Enum.map(&{&1, ordering_private?(&1, viewer)})
          |> Enum.sort_by(fn {item, private?} -> {private?, item_order(item)} end)
          |> Enum.map(&elem(&1, 0))

        shown = ordered |> Enum.drop(offset) |> Enum.take(@schedule_limit)
        more? = length(ordered) > offset + @schedule_limit

        creators =
          WorkVisibility.describe_creators(
            project,
            org.salix_tenant_id,
            Enum.map(shown, fn {_type, _item, _at, creator} -> creator end)
          )

        titles = task_titles(project, shown)

        rows =
          Enum.map(shown, fn {type, item, _at, creator} ->
            public =
              case type do
                :schedule -> public_schedule(item, org, project, creators, titles)
                :loop -> DashboardSwarmLoops.public_loop(item, org, project, creators, titles)
              end

            cond do
              WorkVisibility.masked?(public["kind"], creator, creators, viewer) ->
                {WorkVisibility.mask(public), nil}

              WorkVisibility.manages?(creator, creators, viewer) ->
                {name_places(public, item), if(type == :schedule, do: item)}

              type == :schedule ->
                {public, item}

              true ->
                {public, nil}
            end
          end)

        duplicates =
          rows |> Enum.flat_map(fn {_public, raw} -> List.wrap(raw) end) |> duplicate_ids()

        preset_opts =
          case Keyword.get(opts, :preset_status_timeout) do
            timeout when is_integer(timeout) and timeout > 0 -> [timeout: timeout]
            _ -> []
          end

        {:ok,
         %{
           "project" => public_project(project, role),
           "status" => "ok",
           "loops_status" => loops_status,
           "missing_presets" =>
             DashboardSwarmLoops.missing_presets(org, project, role, loops_status, preset_opts),
           "schedules" =>
             rows
             |> Enum.map(fn {public, _raw} ->
               Map.put(public, "duplicate", MapSet.member?(duplicates, public["id"]))
             end)
             |> Enum.sort_by(&(&1["private"] == true)),
           "truncated" => more?,
           "next_cursor" => if(more?, do: Integer.to_string(offset + @schedule_limit))
         }}

      {:error, _reason} ->
        {:ok,
         %{
           "project" => public_project(project, role),
           "status" => "unavailable",
           "schedules" => [],
           "truncated" => false,
           "next_cursor" => nil
         }}
    end
  end

  defp ordering_private?({:schedule, schedule, _at, creator}, viewer) do
    kind = WorkVisibility.kind(Schedules.source(schedule), schedule["origin_chat"])
    WorkVisibility.masked?(kind, creator, %{}, viewer)
  end

  defp ordering_private?({:loop, loop, _at, creator}, viewer),
    do: WorkVisibility.masked?(DashboardSwarmLoops.kind(loop), creator, %{}, viewer)

  # A cursor is the offset of the page's first row; anything else starts over.
  defp page_offset(cursor) when is_binary(cursor) do
    case Integer.parse(cursor) do
      {offset, ""} when offset >= 0 -> offset
      _invalid -> 0
    end
  end

  defp page_offset(_cursor), do: 0

  @task_title_reads 20
  @task_title_ms 3_000

  # The titles of the listed Task schedules' Tasks: at most 20 reads, a few
  # at a time; a Task that does not answer in time shows without its title.
  defp task_titles(project, items) do
    items
    |> Enum.flat_map(fn
      {:schedule, %{"target_type" => "task", "conversation_id" => id}, _at, _creator} -> [id]
      {:loop, %{"task_conversation_id" => id}, _at, _creator} when is_binary(id) -> [id]
      _other -> []
    end)
    |> Enum.uniq()
    |> Enum.take(@task_title_reads)
    |> SystemsClock.async_stream(
      &task_title(project.salix_group_id, &1),
      max_concurrency: 4,
      timeout: @task_title_ms,
      on_timeout: :kill_task
    )
    |> Enum.reduce(%{}, fn
      {:ok, {id, title}}, acc when is_binary(title) -> Map.put(acc, id, title)
      _other, acc -> acc
    end)
  end

  @doc """
  Delete one schedule. A task schedule clears the task's binding and keeps the
  task; an agent schedule is deleted in Salix. Answers the refreshed list.
  """
  def delete_schedule(org, user, project, role, schedule_id) do
    if role == "admin" do
      with {:ok, schedules} <- Schedules.list_project_schedules(project),
           :ok <- delete_listed(schedules, schedule_id, project, user) do
        schedules(org, user, project, role)
      else
        {:error, :not_found} ->
          {:error, 404, "schedule_not_found", gettext("That schedule no longer exists."), %{}}

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Could not delete the schedule."), %{}}
      end
    else
      record_denied(
        org,
        user,
        project,
        "project_schedule.deleted",
        "project_schedule",
        "schedule",
        %{"schedule_id_configured" => not is_nil(text(schedule_id))}
      )

      forbidden(gettext("Only Agent Swarm admins can manage schedules."))
    end
  end

  @doc """
  Pause or resume one agent schedule. Answers the refreshed list. A Task's
  schedule follows its Task and is not paused here.
  """
  def set_schedule_paused(org, user, project, role, schedule_id, paused?) do
    action = if paused?, do: "project_schedule.paused", else: "project_schedule.resumed"

    if role == "admin" do
      case Schedules.set_project_schedule_paused(project, schedule_id, paused?, audit_opts(user)) do
        {:ok, _schedule} ->
          schedules(org, user, project, role)

        {:error, :not_found} ->
          {:error, 404, "schedule_not_found", gettext("That schedule no longer exists."), %{}}

        {:error, :agent_archived} ->
          {:error, 409, "agent_archived",
           gettext("Its agent is archived. Unarchive the agent to resume this schedule."), %{}}

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Could not change the schedule."), %{}}
      end
    else
      record_denied(
        org,
        user,
        project,
        action,
        "project_schedule",
        "schedule",
        %{"schedule_id_configured" => not is_nil(text(schedule_id))}
      )

      forbidden(gettext("Only Agent Swarm admins can manage schedules."))
    end
  end

  @doc """
  Change when one agent schedule fires: once at a time, on a cron in a time
  zone, or every interval (`SchedulePresentation.to_agent_recurrence/1`).
  Answers the refreshed list. A Task's schedule is changed in task detail.
  """
  def edit_schedule(org, user, project, role, schedule_id, params) do
    if role == "admin" do
      with {:ok, recurrence} <- SchedulePresentation.to_agent_recurrence(form_params(params)),
           {:ok, _schedule} <-
             Schedules.update_project_schedule(project, schedule_id, recurrence, audit_opts(user)) do
        schedules(org, user, project, role)
      else
        {:error, :not_found} ->
          {:error, 404, "schedule_not_found", gettext("That schedule no longer exists."), %{}}

        {:error, :run_at_passed} ->
          invalid_time(gettext("That time has passed. Pick a time still to come."))

        {:error, :invalid_run_at} ->
          invalid_time(gettext("Pick a date and a time that exist in that time zone."))

        {:error, :invalid_timezone} ->
          invalid_time(gettext("Pick a time zone from the list."))

        {:error, :invalid_schedule} ->
          invalid_time(
            gettext("Check the repeat: a cron needs five fields and an interval a whole number.")
          )

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Could not change the schedule."), %{}}
      end
    else
      record_denied(
        org,
        user,
        project,
        "project_schedule.updated",
        "project_schedule",
        "schedule",
        %{"schedule_id_configured" => not is_nil(text(schedule_id))}
      )

      forbidden(gettext("Only Agent Swarm admins can manage schedules."))
    end
  end

  defp invalid_time(message), do: {:error, 422, "invalid_schedule", message, %{}}

  @doc "How a schedule form reads, as the saved schedule will."
  def preview_schedule(params) do
    params = form_params(params)

    recurrence =
      case SchedulePresentation.to_agent_recurrence(params) do
        {:ok, %{"cron" => cron, "timezone" => timezone}} ->
          if cron_reachable?(cron, timezone),
            do: SchedulePresentation.recurrence(params),
            else: nil

        {:ok, _recurrence} ->
          SchedulePresentation.recurrence(params)

        {:error, _invalid} ->
          nil
      end

    {:ok, %{"recurrence" => recurrence}}
  end

  defp cron_reachable?(cron, timezone) do
    now_ms = SystemsClock.system_time(:millisecond)

    with {:ok, ce} <- Crontab.CronExpression.Parser.parse(cron),
         {:ok, utc} <- DateTime.from_unix(now_ms, :millisecond),
         {:ok, zoned} <- DateTime.shift_zone(utc, timezone),
         from =
           zoned
           |> DateTime.to_naive()
           |> then(&%{&1 | second: 0, microsecond: {0, 0}})
           |> NaiveDateTime.add(60, :second),
         {:ok, _next} <- Crontab.Scheduler.get_next_run_date(ce, from) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp form_params(params) do
    given =
      params
      |> Map.take(~w(mode interval_value interval_unit cron timezone run_at))
      |> Map.new(fn {key, value} -> {key, if(is_binary(value), do: value, else: "")} end)

    Map.merge(SchedulePresentation.form_values(%{}), given)
  end

  defp delete_listed(schedules, schedule_id, project, user) do
    case Enum.find(schedules, &(&1["id"] == schedule_id)) do
      %{"target_type" => "task", "conversation_id" => conversation_id} ->
        with {:ok, _conversation} <-
               Conversations.delete_project_task_schedule(
                 project,
                 conversation_id,
                 audit_opts(user)
               ),
             do: :ok

      %{"target_type" => "agent"} ->
        Schedules.delete_project_schedule(project, schedule_id, audit_opts(user))

      _missing ->
        {:error, :not_found}
    end
  end

  @doc "Personal Comma attribution projected only from the matched organization task."
  def personal_origins(org, project, conversations) do
    refs =
      for %{
            "conversation_id" => task,
            "source_refs" => %{"task_request_id" => "srq_" <> _ = request}
          } <-
            Enum.take(conversations, @task_page),
          do: {request, task}

    adapter = CommaTeamWorkspace.impl()

    with [_ | _] <- refs,
         true <- Code.ensure_loaded?(adapter),
         true <- function_exported?(adapter, :personal_dashboard_origins, 3),
         {:ok, origins} when map_size(origins) > 0 <-
           adapter.personal_dashboard_origins(org.id, project.id, refs) do
      users = Map.values(origins)

      names =
        from(m in OrgMembership,
          join: u in User,
          on: u.id == m.user_id,
          where: m.org_id == ^org.id and m.user_id in ^users,
          select: {u.id, u.name}
        )
        |> Repo.all()
        |> Map.new()

      Map.new(origins, fn {task, user} ->
        name = text(names[user])
        safe_name = if name && !String.contains?(name, "@"), do: name
        {task, %{"member_name" => safe_name}}
      end)
    else
      _ -> %{}
    end
  end

  defp public_task(conversation, org, project, origins) do
    id = conversation["conversation_id"]

    %{
      "id" => id,
      "title" => text(conversation["title"]),
      "status" => text(conversation["status"]) || "active",
      "kind" => text(conversation["kind"]),
      "scheduled" => scheduled?(conversation),
      "updated_at" => iso_timestamp(conversation["updated_at"]),
      "href" => task_href(org, project, id)
    }
    |> put_present("personal_comma_source", origins[id])
  end

  defp scheduled?(%{"schedule" => %{"schedule_id" => id}}), do: not is_nil(text(id))
  defp scheduled?(_conversation), do: false

  # A title is decoration: a read that fails leaves the Task untitled.
  defp task_title(group_id, id) do
    case BridgeForTeams.Salix.Client.impl().get_group_conversation(group_id, id) do
      {:ok, %{"title" => title}} -> {id, text(title)}
      _unreadable -> {id, nil}
    end
  rescue
    _error -> {id, nil}
  catch
    _kind, _reason -> {id, nil}
  end

  defp public_schedule(schedule, org, project, creators, titles) do
    task? = schedule["target_type"] == "task"
    source = Schedules.source(schedule)

    %{
      "id" => schedule["id"],
      "type" => "schedule",
      "target" => if(task?, do: "task", else: "agent"),
      "agent_name" => if(task?, do: nil, else: schedule["agent_name"]),
      "task_title" => if(task?, do: titles[schedule["conversation_id"]]),
      "prompt" => if(task?, do: nil, else: text(schedule["prompt"])),
      "recurrence" => SchedulePresentation.recurrence(schedule),
      "form" => SchedulePresentation.form_values(schedule),
      "once" => is_integer(schedule["run_at"]),
      "source" => source,
      "kind" => WorkVisibility.kind(source, schedule["origin_chat"]),
      "created_in" => created_in(schedule["origin_chat"]),
      "deliver_to" => deliver_to(schedule["deliver_to"]),
      "private" => false,
      "last_outcome" => schedule["last_outcome"],
      "creator" => WorkVisibility.public_creator(schedule["ifc_creator"], creators),
      "status" => schedule_status(schedule),
      "next_run_at" => iso_timestamp(schedule["next_fire_at"]),
      "last_run_at" => iso_timestamp(schedule["last_run"]),
      "href" =>
        if(task?,
          do: task_href(org, project, schedule["conversation_id"]),
          else: "/orgs/#{org.slug}/projects/#{project.id}/agents/#{schedule["bft_agent_id"]}"
        )
    }
  end

  # The chat a schedule was asked for in: its app and whether it is private.
  # Not where it posts: the text may name another chat. Chat ids stay out of
  # dashboard answers; names only for who manages it (`name_places/2`).
  defp created_in(%{"provider" => provider} = chat),
    do: %{"provider" => provider, "private" => chat["private"]}

  defp created_in(_chat), do: nil

  # Where it posts, as the agent stated it when it made the schedule (its app
  # and whether the chat is private); `nil` when it did not say.
  defp deliver_to(%{"provider" => provider, "chat_id" => chat} = target)
       when is_binary(provider) and is_binary(chat),
       do: %{"provider" => provider, "private" => target["private"]}

  defp deliver_to(_target), do: nil

  @doc """
  `public` with the names of its chats, for a viewer who manages it (a
  swarm admin, or the person who asked): the group where it was asked when
  the provider sent its title, else the person of a private chat; the chat
  it posts to as the agent named it. A name that is not known is left out.
  The names go out as `name`: `BridgeForTeamsWeb.ResponseSanitizer` blanks
  every `chat_name` key, which hides chat names from answers that carry
  other people's chats, not from the people who manage these.
  """
  def name_places(public, raw) do
    origin = raw["origin_chat"] || %{}

    asked_in =
      if origin["private"] == true,
        do: get_in(public, ["creator", "name"]),
        else: text(origin["chat_name"])

    public
    |> name_place("created_in", asked_in)
    |> name_place("deliver_to", text(get_in(raw, ["deliver_to", "chat_name"])))
  end

  defp name_place(%{} = public, key, name) when is_binary(name) do
    case public[key] do
      %{} = place -> Map.put(public, key, Map.put(place, "name", name))
      _none -> public
    end
  end

  defp name_place(public, _key, _name), do: public

  # Soonest first; then what has no next run (paused, waiting on events,
  # ended), newest first, with a stable (type, id) tie-breaker for paging.
  defp item_order({type, item, at, _creator}) when is_integer(at),
    do: {0, at, item_tie(type, item)}

  defp item_order({type, item, _at, _creator}),
    do: {1, -(item["created_at"] || 0), item_tie(type, item)}

  defp item_tie(:schedule, item), do: {0, item["id"] || ""}
  defp item_tie(:loop, item), do: {1, item["loop_id"] || ""}

  defp loop_next_run(%{"status" => "active", "next_run_at" => at}) when is_integer(at), do: at
  defp loop_next_run(_loop), do: nil

  # Active agent schedules that send the same text to the same agent: likely
  # asked for twice, or moved without removing the old one.
  defp duplicate_ids(schedules) do
    schedules
    |> Enum.filter(
      &(&1["target_type"] == "agent" and is_binary(&1["prompt"]) and &1["status"] != "paused")
    )
    |> Enum.group_by(&{&1["agent_id"], &1["prompt"] |> String.trim() |> String.downcase()})
    |> Enum.flat_map(fn
      {_key, [_, _ | _] = same} -> Enum.map(same, & &1["id"])
      _single -> []
    end)
    |> MapSet.new()
  end

  defp schedule_status(%{"status" => "paused", "paused_by" => "archive"}), do: "archived"
  defp schedule_status(%{"status" => "paused"}), do: "paused"
  defp schedule_status(_schedule), do: "active"

  defp public_project(project, role),
    do: %{"id" => project.id, "name" => project.name, "role" => role}

  defp task_href(org, project, id), do: "/orgs/#{org.slug}/projects/#{project.id}/tasks/#{id}"

  defp record_denied(org, user, project, action, resource_type, surface, metadata) do
    _ =
      Observability.record_write_attempt(%{
        org_id: org.id,
        actor_user_id: user.id,
        actor_label: actor_label(user),
        action: action,
        resource_type: resource_type,
        resource_label: project.name,
        result: "denied",
        reason: :forbidden,
        request_id: SystemsRuntime.Proc.uuid(),
        surface: surface,
        metadata:
          Map.merge(
            %{
              "project_id" => project.id,
              "salix_group_id" => project.salix_group_id,
              "surface" => surface
            },
            metadata
          )
      })

    :ok
  end

  defp forbidden(message), do: {:error, 403, "forbidden", message, %{}}

  defp audit_opts(user),
    do: [
      actor_user_id: user.id,
      actor_label: actor_label(user),
      request_id: SystemsRuntime.Proc.uuid()
    ]

  defp actor_label(user), do: text(user.email) || text(user.name) || user.id

  # Salix stores times as unix seconds or milliseconds.
  defp iso_timestamp(value) when is_integer(value) do
    unit = if value > 99_999_999_999, do: :millisecond, else: :second

    case DateTime.from_unix(value, unit) do
      {:ok, datetime} -> DateTime.to_iso8601(datetime)
      _ -> nil
    end
  end

  defp iso_timestamp(value) when is_binary(value), do: value
  defp iso_timestamp(_value), do: nil

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_value), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
