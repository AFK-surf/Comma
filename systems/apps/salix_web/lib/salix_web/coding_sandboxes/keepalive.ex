defmodule SalixWeb.CodingSandboxes.Keepalive do
  @moduledoc """
  Runtime keepalive and segmented metering of managed sandboxes
  (`SalixWeb.CodingSandboxes`). See docs/compute-devices.md#coding-sandboxes.

  ## Keepalive leases

  Only a Task attached to a member sandbox (`member_coding_sandbox`) holds a
  lease. The lease is the Task attachment's `keepalive_until` (ms). The Task's
  own Worker sets, renews or releases it (`set/3`, the Worker API
  `internal.task.keepalive`); no other Task's activity renews it. A lease is
  at most #{30} days from the call. A lease set on an idle attachment makes it
  active again.

    * While a Task holds an unexpired lease, its idle check does not stop the
      sandbox (`hold/1`), and the attachment does not become idle. The
      sandbox stops by the usual idle rules after all leases are released or
      expire.
    * A lease of 4 days or more gets one notice less than 72 hours before it
      expires (`keepalive_reminded_for`). A shorter lease is already within
      that window when it is set, so it gets none. The notice reaches the
      running Session as input, so the Agent renews the lease or lets it
      expire.
    * A Task that ends (`detach_shared`) loses its lease. A run that is lost
      or fails loses every lease on the sandbox, as does a deterministic
      billing refusal, which also stops it.
    * The owner or a Workspace manager releases all leases of a member sandbox
      (`release_all/3`) under its row lock. Each attached Task is then checked
      at once.

  A Session that only waits (`waiting`) without a lease is stopped once the
  station reports it has waited 2 hours (`waiting_limit_ms/0`), timed as an
  idle Session is.

  ## Segmented metering

  Metering goes through an outbox (`pending_meters`). The `ready` check of a
  running sandbox (every 5 minutes) cuts its full 15-minute segments from the
  cursor (`meter_cursor_ms`, else `ready_at`) and queues them, and a stop
  queues the rest of the run, each in the same row-locked write that moves
  the cursor or ends the run (`enqueue/5`). After the write commits, the
  outbox is metered (`SalixWeb.CodingSandboxes`); what the meter did not take
  stays queued for the next check, with the same source key. The first
  segment is charged to the billing owner read at `ready`, each later one to
  the owner read at the check that moved the cursor to its start. The fee
  control is asked again every 15 minutes of the run: a deterministic
  refusal stops the sandbox; an unanswered one is retried at the next check.
  """

  require Logger

  alias SalixStore.CodingSandboxes, as: Store

  @day_ms 24 * 3_600_000
  @max_days 30
  @remind_before_ms 72 * 3_600_000
  @remind_min_days 4
  @waiting_limit_ms 2 * 3_600_000
  @segment_ms 15 * 60_000
  @ready_check_ms 300_000
  @shown_tasks 200
  @max_segments_per_check 8

  def max_days, do: @max_days
  def segment_ms, do: @segment_ms
  def waiting_limit_ms, do: @waiting_limit_ms

  # --- Leases

  @doc """
  Sets (`days`, 1..#{@max_days}) or releases (`false`) the keepalive lease of
  Task `conversation` in Group `group`. Answers
  `{:ok, %{"keepalive_until" => iso | nil}}`, or `{:error, reason}`:
  `:not_member_sandbox` for a Task without a member sandbox,
  `:task_detached` for one that left it, `:sandbox_not_running` while its
  sandbox does not run, `:invalid_days` for a bad length.
  """
  def set(group, conversation, days) when is_binary(group) and is_binary(conversation) do
    with {:ok, lease} <- lease(days),
         {:ok, tenant} <- tenant_of(group),
         {:ok, task} <- member_task(tenant, conversation),
         {:ok, saved} <-
           Store.update(Store.task_ref(task), fn live ->
             status = live.spec["attachment_status"]

             cond do
               status not in ["active", "idle", "reopening"] ->
                 {:error, :task_detached}

               # A lease holds a running sandbox; a release is always taken.
               is_integer(lease["keepalive_until"]) and
                   live.spec["state"] not in ["starting", "ready"] ->
                 {:error, :sandbox_not_running}

               true ->
                 {:ok,
                  live.spec
                  |> Map.merge(lease)
                  |> Map.put("next_check_at", iso_in(0))
                  |> Map.put(
                    "attachment_status",
                    if(status == "idle" and is_integer(lease["keepalive_until"]),
                      do: "active",
                      else: status
                    )
                  )}
             end
           end) do
      poke()
      {:ok, %{"keepalive_until" => iso(saved.spec["keepalive_until"])}}
    end
  end

  def set(_group, _conversation, _days), do: {:error, :invalid_days}

  defp lease(false), do: {:ok, %{"keepalive_until" => nil, "keepalive_reminded_for" => nil}}
  defp lease(true), do: lease(@max_days)

  defp lease(days) when is_integer(days) and days in 1..@max_days do
    until = now_ms() + days * @day_ms

    {:ok,
     %{
       "keepalive_until" => until,
       "keepalive_reminded_for" => if(days < @remind_min_days, do: until)
     }}
  end

  defp lease(_days), do: {:error, :invalid_days}

  defp member_task(tenant, conversation) do
    case Store.get_by_conversation(tenant, conversation) do
      {:ok, %{task_id: task_id} = task} when is_binary(task_id) ->
        if Store.shared?(task), do: {:ok, task}, else: {:error, :not_member_sandbox}

      _ ->
        {:error, :not_member_sandbox}
    end
  end

  @doc "Whether Task spec `spec` holds an unexpired lease now."
  def held?(%{"keepalive_until" => until}) when is_integer(until), do: until > now_ms()
  def held?(_spec), do: false

  @doc """
  The idle check of a Task that holds a lease: the 72-hour notice when due,
  then the next check, at most 5 minutes later and at the lease's expiry.
  Answers `{:hold, delay_ms}`.
  """
  def hold(%{spec: spec} = task) do
    until = spec["keepalive_until"]
    left = until - now_ms()

    if left <= @remind_before_ms and spec["keepalive_reminded_for"] != until do
      remind(task, until)
    end

    {:hold, max(min(@ready_check_ms, left), 0)}
  end

  defp remind(%{spec: spec} = task, until) do
    expires =
      until
      |> DateTime.from_unix!(:millisecond)
      |> Calendar.strftime("%Y-%m-%d %H:%M UTC")

    case SalixWeb.StationTasks.notice(
           spec["group_id"],
           spec["conversation_id"],
           spec["agent_id"],
           "keepalive:#{until}",
           "This Task keeps its sandbox running in the background until #{expires}. " <>
             "If the background work must go on after that, check that it still runs and " <>
             "renew the keepalive. Otherwise do nothing: the sandbox stops when it is idle " <>
             "after that time."
         ) do
      {:ok, _} ->
        Store.update(Store.task_ref(task), fn live ->
          if live.spec["keepalive_until"] == until,
            do: {:ok, Map.put(live.spec, "keepalive_reminded_for", until)},
            else: {:error, :lease_changed}
        end)

      {:error, reason} ->
        Logger.warning("a sandbox keepalive notice was not written: #{inspect(reason)}")
    end
  end

  @doc """
  The member sandbox's keepalive for the product: `active` while the
  sandbox runs and an active Task holds an unexpired lease, the latest expiry
  (`until`, ms), how many Tasks hold one (`task_count`) and the first
  #{@shown_tasks} of them (`task_ids`).
  """
  def status(tenant, group, member) do
    with {:ok, workload} <- Store.get_member(tenant, group, member) do
      {count, leases} = Store.keepalive_leases(workload, now_ms(), @shown_tasks)
      running? = workload.spec["state"] in ~w(starting ready)

      %{
        active: running? and count > 0,
        until: if(leases != [], do: hd(leases).until),
        task_count: count,
        task_ids: Enum.map(leases, & &1.conversation_id),
        state: workload.spec["state"]
      }
    else
      _ -> %{active: false, until: nil, task_count: 0, task_ids: [], state: nil}
    end
  end

  @doc """
  Releases every lease on the member sandbox of `member` and checks its Tasks
  at once. Answers `{:ok, released}` or `{:error, :not_found}`.
  """
  def release_all(tenant, group, member) do
    with {:ok, workload} <- Store.get_member(tenant, group, member) do
      release_workload(workload)
    end
  end

  defp release_workload(workload) do
    with {:ok, released} <- Store.release_keepalives(workload, now_ms()) do
      Store.next_shared_check(
        workload.id,
        workload.generation,
        DateTime.to_iso8601(SystemsClock.utc_now())
      )

      poke()
      {:ok, released}
    end
  end

  # --- Waiting without a lease

  @doc """
  Whether Session status `status` only waits (`waiting`, nothing pending, no
  turn running): `{:waiting, for_ms}` with how long the station says it has
  waited (nil when unknown), else `:no`.
  """
  def waiting(%{pending: 0} = status) do
    slots =
      case status[:slots] do
        [_ | _] = slots -> slots
        _ -> [status]
      end

    if Enum.all?(slots, &(&1.state in [:waiting, :idle, :gone])) and
         Enum.any?(slots, &(&1.state == :waiting)) do
      # A slot that went idle since its last turn bounds the wait too.
      waited = for %{state: state, for_ms: ms} <- slots, state != :gone, is_integer(ms), do: ms
      {:waiting, Enum.min(waited, fn -> nil end)}
    else
      :no
    end
  end

  def waiting(_status), do: :no

  # --- Segmented metering

  @doc "The open segment's start: `meter_cursor_ms` within this run, else `ready_at`."
  def cursor(%{"ready_at" => ready} = spec) when is_integer(ready) do
    case spec["meter_cursor_ms"] do
      at when is_integer(at) and at >= ready -> at
      _ -> ready
    end
  end

  def cursor(_spec), do: nil

  @doc """
  The billing owner the open segment is charged to: the one read at its
  start, else `owner_now` (`nil` when the Group could not be read).
  """
  def segment_owner(spec, owner_now) do
    case spec["meter_owner"] do
      %{"from" => from, "owner" => owner} when is_map(owner) ->
        if from == cursor(spec), do: owner, else: owner_now

      _ ->
        owner_now
    end
  end

  @doc """
  The Group's billing owner now: `{:ok, owner}` (`%{}` when it has none or
  is gone), or `{:error, reason}` when its record cannot be read now. A
  failed read is no owner: nothing is charged to `%{}` for it.
  """
  def read_billing_owner(group) do
    case SalixIM.GroupDirectory.get_group(group) do
      {:ok, record} -> {:ok, record["billing_owner"] || %{}}
      {:error, :not_found} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "`read_billing_owner/1`'s owner, or `nil` when it could not be read."
  def billing_owner_or_nil(group) do
    case read_billing_owner(group) do
      {:ok, owner} -> owner
      {:error, _reason} -> nil
    end
  end

  @doc "The last fee-control check of this run: `auth_checked_at` within it, else `ready_at`."
  def auth_checked(%{"ready_at" => ready} = spec) when is_integer(ready) do
    case spec["auth_checked_at"] do
      at when is_integer(at) and at >= ready -> at
      _ -> ready
    end
  end

  def auth_checked(_spec), do: nil

  @doc """
  A metering interval of the run of `generation`, self-contained so it can be
  metered again later: `from`..`to` (ms), the generation, size, sandbox name
  and billing owner. Its source key names the Workload, generation and both
  bounds, so a retry of the same interval is the same charge.
  """
  def interval(spec, generation, from, to, owner) do
    %{
      "from" => from,
      "to" => to,
      "generation" => generation,
      "size" => spec["size"] || "default",
      "sandbox" => spec["sandbox"],
      "owner" => owner
    }
  end

  @doc """
  Moves the run's metering into the outbox (`pending_meters`), on the fixed
  #{div(@segment_ms, 60_000)}-minute grid from the cursor, in the spec `spec` of a
  generation, read under its row lock: the caller writes the result in the
  same transaction, and meters the outbox after it commits.

  Running (`until: now`), only full segments are cut, at most
  #{@max_segments_per_check} per check. Stopping (`stop: now`), the rest of the
  run is cut too, its last segment ending at the stop (a tail under a second
  is dropped). The first segment of a run is charged to the billing owner
  read when it became ready; each later one to the owner read at the check
  that moved the cursor to its start (`owner_now` here). A new billing account
  so takes effect from the next check that moves the cursor. An owner that
  could not be read (`owner_now: nil`) is queued as `nil` and read again when
  the segment is metered; a running check that cuts nothing records the
  owner it read for a cursor that has none.

  Answers the spec with the segments queued, the cursor at the last one's
  end and `meter_owner` from there.
  """
  def enqueue(spec, generation, now, owner_now, mode \\ :running) do
    start = cursor(spec)

    if is_integer(start) do
      segments = cut(start, now, mode)

      case segments do
        [] ->
          if mode == :running and is_map(owner_now) and not owned_from?(spec, start),
            do: Map.put(spec, "meter_owner", %{"from" => start, "owner" => owner_now}),
            else: spec

        _ ->
          first_owner = segment_owner(spec, owner_now)

          queued =
            segments
            |> Enum.with_index()
            |> Enum.map(fn {{from, to}, i} ->
              interval(spec, generation, from, to, if(i == 0, do: first_owner, else: owner_now))
            end)

          {_, last_stop} = List.last(segments)

          spec =
            spec
            |> Map.update("pending_meters", queued, &(&1 ++ queued))
            |> Map.put("meter_cursor_ms", last_stop)

          if is_map(owner_now),
            do: Map.put(spec, "meter_owner", %{"from" => last_stop, "owner" => owner_now}),
            else: Map.delete(spec, "meter_owner")
      end
    else
      spec
    end
  end

  defp owned_from?(%{"meter_owner" => %{"from" => from, "owner" => owner}}, start),
    do: from == start and is_map(owner)

  defp owned_from?(_spec, _start), do: false

  defp cut(start, now, :running) do
    for k <- 0..(@max_segments_per_check - 1),
        start + (k + 1) * @segment_ms <= now,
        do: {start + k * @segment_ms, start + (k + 1) * @segment_ms}
  end

  defp cut(start, now, :stop) do
    full = div(max(now - start, 0), @segment_ms)

    whole =
      for k <- 0..(full - 1)//1, do: {start + k * @segment_ms, start + (k + 1) * @segment_ms}

    tail_from = start + full * @segment_ms

    if now - tail_from >= 1_000, do: whole ++ [{tail_from, now}], else: whole
  end

  @doc "Whether full segments of the running spec are still left to cut."
  def backlog?(spec, now) do
    start = cursor(spec)
    spec["state"] == "ready" and is_integer(start) and now - start >= @segment_ms
  end

  @doc """
  The ready check's metering and fee control. Metering moves the run's full
  segments into the outbox under the row lock (`enqueue/5` through
  `update.(workload, fun)`); the caller meters the outbox after the check.
  The fee control is asked again every #{div(@segment_ms, 60_000)} minutes of the run
  (`auth_checked_at`), whatever the meter does (`authorize.(spec, owner)`).
  The Group's billing owner is read once per check for both; a read that
  fails decides nothing, and the fee control is asked again next check.

  Answers `{:ok, workload}` (as written), or `{:refused, workload, reason}`
  when the fee control refused deterministically.
  """
  def settle(%{generation: generation} = workload, update, authorize) do
    now = now_ms()
    owner_read = read_billing_owner(workload.spec["group_id"])

    owner_now =
      case owner_read do
        {:ok, owner} -> owner
        {:error, _reason} -> nil
      end

    workload =
      case update.(workload, fn live ->
             if live["state"] == "ready",
               do: enqueue(live, generation, now, owner_now),
               else: live
           end) do
        {:ok, written} -> written
        :error -> workload
      end

    checked = auth_checked(workload.spec)

    if is_integer(checked) and now - checked >= @segment_ms,
      do: authorize_run(workload, now, owner_read, update, authorize),
      else: {:ok, workload}
  end

  defp authorize_run(workload, _now, {:error, reason}, _update, _authorize) do
    Logger.warning("a running sandbox's billing was not decided: #{inspect(reason)}")
    {:ok, workload}
  end

  defp authorize_run(%{spec: spec} = workload, now, {:ok, owner}, update, authorize) do
    case authorize.(spec, owner) do
      :ok ->
        case update.(workload, fn live ->
               if live["state"] == "ready",
                 do: Map.put(live, "auth_checked_at", now),
                 else: live
             end) do
          {:ok, written} -> {:ok, written}
          :error -> {:ok, workload}
        end

      {:error, {:billing_unavailable, decision}} ->
        {:refused, workload, SalixAgent.BillingAvailability.error(decision)["message"]}

      {:error, reason} ->
        Logger.warning("a running sandbox's billing was not decided: #{inspect(reason)}")
        {:ok, workload}
    end
  end

  # --- Helpers

  defp poke do
    case GenServer.whereis(SalixWeb.CodingSandboxes) do
      nil -> :ok
      pid -> send(pid, :poke)
    end
  end

  defp tenant_of(group) do
    case SalixIM.GroupDirectory.get_group(group) do
      {:ok, %{"tenant_id" => tenant}} when is_binary(tenant) -> {:ok, tenant}
      _ -> {:error, :not_member_sandbox}
    end
  end

  defp iso(nil), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp iso_in(ms), do: iso(now_ms() + ms)
  defp now_ms, do: SystemsClock.system_time(:millisecond)
end
