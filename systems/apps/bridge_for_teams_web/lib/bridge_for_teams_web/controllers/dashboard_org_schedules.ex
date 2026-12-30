defmodule BridgeForTeamsWeb.DashboardOrgSchedules do
  @moduledoc """
  The organization's Schedules page for `DashboardAPIController`: the
  schedules and Background Loops of every Agent Swarm the viewer can open,
  in one list, the next to run first and private rows last.

  Each Swarm is read as its own Scheduled view reads it
  (`DashboardSwarmTasks.schedules/4`), with the viewer's role on that Swarm,
  so the same visibility holds: a Swarm admin reads every schedule, a member
  reads another person's private reminder only as theirs. Each row names its
  Swarm and says whether the viewer manages it; writes go to the Swarm's own
  schedule endpoints.

  Paging, so no schedule is out of reach: Swarms are read 50 at a time by
  name (`swarm_cursor`, answered as `next_swarm_cursor`), 4 at a time, each
  within 8 seconds, each its first page of schedules. A Swarm with more is
  named under `more` with the cursor of its next page, which `project` +
  `cursor` reads (answered with `page_of`). A Swarm that does not answer in
  time, fails its Salix read or raises is listed under `unavailable`, and
  one whose Loops alone could not be read under `loops_unavailable`.
  `swarms` names the Swarms this answer read.
  """

  alias BridgeForTeams.{Memberships, Projects}
  alias BridgeForTeamsWeb.DashboardSwarmTasks

  @swarm_limit 50
  @concurrency 4
  @swarm_timeout_ms 8_000
  @preset_status_timeout_ms 3_000

  @doc "One page of the schedules of the Agent Swarms `user` can open in `org`."
  def page(org, user, params \\ %{}) do
    projects = Projects.list_projects_for_user(org.id, user.id)

    case params do
      %{"project" => id, "cursor" => cursor} when is_binary(id) and is_binary(cursor) ->
        read = Enum.filter(projects, &(&1.id == id))
        {:ok, answer(org, user, read, cursor, nil, id)}

      _first ->
        offset = offset(params["swarm_cursor"])
        read = projects |> Enum.drop(offset) |> Enum.take(@swarm_limit)
        more? = length(projects) > offset + @swarm_limit
        next = if more?, do: Integer.to_string(offset + @swarm_limit)
        {:ok, answer(org, user, read, nil, next, nil)}
    end
  end

  defp answer(org, user, read, cursor, next_swarm_cursor, page_of) do
    results =
      read
      |> SystemsClock.async_stream(&swarm_schedules(org, user, &1, cursor),
        max_concurrency: @concurrency,
        timeout: @swarm_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.zip(read)
      |> Enum.map(fn
        {{:ok, {:ok, rows, loops_status, next, missing_presets}}, project} ->
          {:ok, rows, loops_status, next, missing_presets, project}

        {_failed, project} ->
          {:unavailable, project}
      end)

    rows =
      for {:ok, rows, _loops, _next, _missing, _project} <- results, row <- rows, do: row

    missing_presets =
      for {:ok, _rows, _loops, _next, missing, _project} <- results,
          preset <- missing,
          do: preset

    %{
      "schedules" => Enum.sort_by(rows, &next_run_order/1),
      "missing_presets" => Enum.uniq_by(missing_presets, &{&1["project"], &1["key"]}),
      "swarms" => Enum.map(read, &swarm/1),
      "unavailable" => for({:unavailable, project} <- results, do: swarm(project)),
      # Swarms whose schedules are listed but whose Loops could not be read.
      "loops_unavailable" =>
        for({:ok, _rows, "unavailable", _next, _missing, project} <- results, do: swarm(project)),
      # Swarms with more schedules than this page, each with its next page.
      "more" =>
        for(
          {:ok, _rows, _loops, next, _missing, project} when is_binary(next) <- results,
          do: Map.put(swarm(project), "cursor", next)
        ),
      "next_swarm_cursor" => next_swarm_cursor,
      # The Swarm whose later schedules this page holds; `nil` for a page of Swarms.
      "page_of" => page_of
    }
  end

  defp offset(cursor) when is_binary(cursor) do
    case Integer.parse(cursor) do
      {offset, ""} when offset >= 0 -> offset
      _invalid -> 0
    end
  end

  defp offset(_cursor), do: 0

  defp swarm(project), do: %{"id" => project.id, "name" => project.name}

  defp swarm_schedules(org, user, project, cursor) do
    with {:ok, role} <- Memberships.project_role(project.id, user.id),
         {:ok, %{"status" => "ok", "schedules" => schedules} = page} <-
           DashboardSwarmTasks.schedules(org, user, project, role, cursor,
             preset_status_timeout: @preset_status_timeout_ms
           ) do
      {:ok,
       Enum.map(
         schedules,
         &Map.merge(&1, %{
           "project" => project.id,
           "swarm_name" => project.name,
           "can_manage" => role == "admin"
         })
       ), page["loops_status"] || "ok", page["next_cursor"], List.wrap(page["missing_presets"])}
    else
      _unavailable -> :unavailable
    end
  rescue
    _error -> :unavailable
  catch
    _kind, _reason -> :unavailable
  end

  # ISO 8601 UTC timestamps sort as text; then rows with no next run; private
  # rows last, so their place tells nothing of their time.
  defp next_run_order(%{"private" => true} = row),
    do: {2, "", row["project"] || "", row["type"] || "schedule", row["id"] || ""}

  defp next_run_order(%{"next_run_at" => at} = row) when is_binary(at),
    do: {0, at, row["project"] || "", row["type"] || "schedule", row["id"] || ""}

  defp next_run_order(row),
    do: {1, "", row["project"] || "", row["type"] || "schedule", row["id"] || ""}
end
