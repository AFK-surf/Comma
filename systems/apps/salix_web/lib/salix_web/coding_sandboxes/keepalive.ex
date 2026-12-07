defmodule SalixWeb.CodingSandboxes.Keepalive do
  @moduledoc """
  Runtime keepalive and segmented metering of managed sandboxes
  (`SalixWeb.CodingSandboxes`). See docs/compute-devices.md#coding-sandboxes.

  ## Keepalive leases

  A Task on a member sandbox (`member_coding_sandbox`) or on its own
  isolated sandbox (`coding_sandbox`) may hold a lease: `keepalive_until`
  (ms) on the Task attachment, or in the isolated Workload's spec. The
  Task's own Worker sets, renews or releases it (`set/4`, the Worker API
  `internal.task.keepalive`); no other Task's activity renews it. A lease is
  at most #{30} days from the call. A lease set on an idle attachment makes it
  active again.

  ## Always-on seats

  A lease keeps a sandbox running, so it takes a seat of the Group's
  organization: quota tenant `K`
  (`SalixStore.StationMembers.canonical_quota_tenant/2`), whose seats are
  set by the platform (`put_limit/3`, none by default). A sandbox holds one
  seat while it runs and any attached Task holds an unexpired lease on it.
  A grant or renewal needs a free seat (the organization's other seats in
  use leave room under its limit), a manager of the Group's stations who
  asks, and time charged to credits (`require_metered`); the count and the
  write are one transaction under the seats' lock
  (`SalixStore.CodingSandboxes.grant_keepalive/3`). Guest Workspaces,
  privacy Swarms and Collaborative Task Groups hold no lease; active
  personal `standard` Workspaces use their own tenant (default limit 0
  until an admin grants seats).
  Releases, expiries and stops give a seat back under the Workload's row
  lock only. A lower limit stops nothing: grants and renewals wait until the
  seats in use fit it. An operator sees the seats in use (`usage/1`) and
  may release a sandbox's leases (`release_workload/2`).

    * While a Task holds an unexpired lease, its idle check does not stop the
      sandbox (`hold/1`), and the attachment does not become idle. The
      sandbox stops by the usual idle rules after all leases are released or
      expire.
    * A lease of 4 days or more gets one notice less than 72 hours before it
      expires (`keepalive_reminded_for`). A shorter lease is already within
      that window when it is set, so it gets none. The notice reaches the
      running Session as input, so the Agent renews the lease or lets it
      expire.
    * A Task that ends (`detach_shared`), fails or goes idle loses its lease.
      A run that is lost, fails or stops loses every lease on the sandbox, as
      does a deterministic billing refusal, which also stops it. A sandbox
      holding a seat whose time is no longer charged to credits loses its
      leases and runs on by the usual idle rules.
    * An isolated sandbox's idle stop claims it under its row lock first
      (`SalixStore.CodingSandboxes.claim_idle_stop/3`): a lease granted
      before the claim keeps it running, and a grant after it is refused.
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
  refusal stops the sandbox; an unanswered one, or an organization pool
  whose month's grant is due but not yet given, is retried at the next
  check.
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
  `{:ok, %{"keepalive_until" => iso | nil}}`, or `{:error, reason}`.

  A release is always taken. A grant or renewal takes a seat of the Group's
  organization (`grant/4`) and is refused with:

    * `:no_sandbox` for a Task without a managed sandbox, `:task_detached`
      for one that left it, `:sandbox_not_running` while its sandbox does
      not run, `:invalid_days` for a bad length;
    * `:keepalive_not_supported_in_collaboration` in a Collaborative Task
      Group, and the product's refusal of a workspace that keeps no sandbox
      running (`SalixStore.StationMembers.canonical_quota_tenant/2`:
      `:keepalive_enterprise_only`, `:keepalive_disallowed_in_privacy_swarm`,
      ...);
    * `:keepalive_forbidden` unless the one who asks manages the Group's
      stations (`SalixStore.StationMembers.manager?/3`): `actor:`; else, to
      renew a lease an `actor:` granted, that actor
      (`keepalive_authorized_by`); else the person whose Task it is;
      `:quota_tenant_unavailable` when the product cannot answer now;
    * `:keepalive_requires_metered_billing` unless the Group's billing
      account pays for it from credits, `:keepalive_metering_unconfigured`
      without a VM meter, `{:billing_unavailable, decision}` when the fee
      control refuses, or its undecided answer;
    * `{:keepalive_limit_reached, limit}` when the organization's other
      sandboxes holding a lease already fill its seats. A renewal needs a
      seat too, so after a lower limit no sandbox renews until the seats in
      use fit it.
  """
  def set(group, conversation, days, opts \\ [])

  def set(group, conversation, days, opts) when is_binary(group) and is_binary(conversation) do
    with {:ok, lease} <- lease(days),
         {:ok, record} <- group_record(group),
         {:ok, task} <- task(record, conversation) do
      if is_integer(lease["keepalive_until"]),
        do: grant(record, task, lease, opts),
        else: write_lease(task, lease)
    end
  end

  def set(_group, _conversation, _days, _opts), do: {:error, :invalid_days}

  @released %{
    "keepalive_until" => nil,
    "keepalive_reminded_for" => nil,
    "keepalive_authorized_by" => nil
  }

  @doc "The spec changes that release a lease."
  def released, do: @released

  defp lease(false), do: {:ok, @released}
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

  # The Task's sandbox, of this Group only.
  defp task(%{"tenant_id" => tenant, "group_id" => group}, conversation) do
    case Store.get_by_conversation(tenant, conversation) do
      {:ok, %{spec: %{"group_id" => ^group}} = task} -> {:ok, task}
      _ -> {:error, :no_sandbox}
    end
  end

  defp grant(%{"tenant_id" => tenant, "group_id" => group} = record, task, lease, opts) do
    with {:ok, quota_tenant} <- quota_tenant(record),
         {:ok, actor, source} <- actor(record, task, opts),
         :ok <- manager(tenant, group, actor),
         :ok <- metered(tenant, group, task.spec["size"]),
         lease = authorized(lease, actor, source),
         {:ok, saved} <-
           Store.grant_keepalive(
             quota_tenant,
             Store.task_ref(task),
             &with_lease(&1, lease, {source, actor})
           ) do
      poke()
      {:ok, %{"keepalive_until" => iso(saved.spec["keepalive_until"])}}
    end
  end

  # Who asks for a lease, checked as a manager of the Group's stations at
  # each grant and renewal: the caller's `actor:`; else, for a renewal of a
  # lease such an actor granted, that actor (`keepalive_authorized_by`), so a
  # Worker renews what a manager granted until the manager is no longer one;
  # else the person whose Task it is.
  defp actor(record, %{spec: spec} = task, opts) do
    case Keyword.get(opts, :actor) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor, :explicit}

      _none ->
        by = spec["keepalive_authorized_by"]

        if held?(spec) and is_binary(by) and by != "",
          do: {:ok, by, :renewal},
          else: {:ok, task_person(record, task), :task}
    end
  end

  # Only an explicit actor's grant is recorded for its renewals; a renewal
  # keeps it, any other grant clears it.
  defp authorized(lease, actor, :explicit), do: Map.put(lease, "keepalive_authorized_by", actor)
  defp authorized(lease, _actor, :renewal), do: lease
  defp authorized(lease, _actor, :task), do: Map.put(lease, "keepalive_authorized_by", nil)

  # The person whose Task it is, as nothing written later can change: the
  # member whose shared sandbox it is; for an isolated sandbox, who asked for
  # the Task as written when it was made and protected from later updates:
  # the Swarm request's member, else `source_refs.ifc_requester` (a provider
  # user through the product's identity binding; one bound to no one is no
  # one). The sandbox's `requester` and the Task's `owner_user_id` can come
  # from a parent conversation or a later update, so they name no one: a Task
  # with no protected requester needs a manager's explicit grant.
  defp task_person(%{"tenant_id" => tenant, "group_id" => group}, %{spec: spec} = task) do
    if Store.shared?(task) do
      present(spec["member_user_id"])
    else
      case SalixWeb.StationTasks.task(group, spec["conversation_id"]) do
        {:ok, conversation} ->
          principal = get_in(conversation, ["source_refs", "ifc_requester"])

          cond do
            swarm = present(SalixIM.TaskRequesterRefs.swarm_request_bft_user_id(conversation)) ->
              swarm

            present(principal) ->
              provider_person(tenant, group, principal)

            true ->
              nil
          end

        _unread ->
          nil
      end
    end
  end

  defp provider_person(tenant, group, principal) when is_binary(principal) do
    with {:ok, decoded} <- SalixAgent.Principal.decode(principal) do
      case SalixAgent.Principal.key(decoded) do
        {:comma_user, user} ->
          present(user)

        {:provider_user, connect_id, subject} ->
          with {:ok, connect} <-
                 SalixIM.ProviderConnects.get_active_connect_by_id(group, connect_id),
               {:ok, user} <-
                 SalixStore.StationMembers.requester(tenant, group, connect, subject) do
            user
          else
            _ -> nil
          end

        _other ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  defp write_lease(task, lease) do
    with {:ok, saved} <- Store.update(Store.task_ref(task), &with_lease(&1, lease, nil)) do
      poke()
      {:ok, %{"keepalive_until" => iso(saved.spec["keepalive_until"])}}
    end
  end

  # Under the Workload's row lock. A lease holds a running sandbox; a release
  # is always taken. A lease set on an idle attachment makes it active again.
  # A renewal by the manager who granted the lease needs that lease still
  # held, granted by them.
  defp with_lease(live, lease, asked) do
    granting? = is_integer(lease["keepalive_until"])
    running? = live.spec["state"] in ["starting", "ready"]

    renewal_lost? =
      match?({:renewal, _}, asked) and
        not (held?(live.spec) and live.spec["keepalive_authorized_by"] == elem(asked, 1))

    if Store.shared?(live) do
      status = live.spec["attachment_status"]

      cond do
        status not in ["active", "idle", "reopening"] ->
          {:error, :task_detached}

        granting? and not running? ->
          {:error, :sandbox_not_running}

        renewal_lost? ->
          {:error, :keepalive_forbidden}

        true ->
          {:ok,
           live.spec
           |> Map.merge(lease)
           |> Map.put("next_check_at", iso_in(0))
           |> Map.put(
             "attachment_status",
             if(status == "idle" and granting?, do: "active", else: status)
           )}
      end
    else
      cond do
        granting? and live.spec["end"] == true -> {:error, :task_detached}
        granting? and not running? -> {:error, :sandbox_not_running}
        renewal_lost? -> {:error, :keepalive_forbidden}
        true -> {:ok, live.spec |> Map.merge(lease) |> Map.put("next_check_at", iso_in(0))}
      end
    end
  end

  # A Collaborative Task Group's sandboxes run for the Task only. A product
  # that cannot answer now grants nothing.
  defp quota_tenant(%{"purpose" => "collaboration"}),
    do: {:error, :keepalive_not_supported_in_collaboration}

  defp quota_tenant(%{"tenant_id" => tenant, "group_id" => group}) do
    case SalixStore.StationMembers.canonical_quota_tenant(tenant, group) do
      {:ok, quota_tenant} -> {:ok, quota_tenant}
      {:denied, reason} -> {:error, reason}
    end
  rescue
    error ->
      Logger.warning("a keepalive's quota tenant was not read: #{Exception.message(error)}")
      {:error, :quota_tenant_unavailable}
  end

  defp manager(tenant, group, actor) when is_binary(actor) and actor != "" do
    if SalixStore.StationMembers.manager?(tenant, group, actor),
      do: :ok,
      else: {:error, :keepalive_forbidden}
  end

  defp manager(_tenant, _group, _actor), do: {:error, :keepalive_forbidden}

  # The Group's time must be charged to credits from the grant on: its
  # billing account, a configured VM meter, and a metered fee decision.
  defp metered(tenant, group, size) do
    with {:ok, owner} <- read_billing_owner(group),
         :ok <- metering_configured() do
      case SalixWeb.CodingSandboxes.authorize_keepalive(
             owner,
             tenant,
             group,
             "sandbox_keepalive_grant",
             "user",
             size
           ) do
        :ok ->
          :ok

        {:error, {:billing_unavailable, %{reason: "keepalive_requires_metered_billing"}}} ->
          {:error, :keepalive_requires_metered_billing}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp metering_configured do
    if is_nil(SystemsRuntime.get_env(:salix_web, :vm_metering_mod)),
      do: {:error, :keepalive_metering_unconfigured},
      else: :ok
  end

  @doc """
  Whether the sandbox `workload` (its machine Workload) holds an always-on
  seat now: a Task holds an unexpired lease on a member sandbox (also one
  leased before seats were counted), or on an isolated one marked with its
  quota tenant.
  """
  def seat_held?(%{spec: spec} = workload) do
    if Store.shared?(workload),
      do: Store.keepalive_held?(workload, now_ms()),
      else: is_binary(spec["keepalive_quota_tenant"]) and held?(spec)
  end

  # --- Always-on seats of an organization

  @doc """
  The always-on seats of quota tenant `quota_tenant` (an organization's
  tenant): `%{"limit" => n, "revision" => r}`, `limit` 0 when it has none
  or they cannot be read.
  """
  def limit(quota_tenant) when is_binary(quota_tenant) do
    Store.always_on_limit(quota_tenant)
  rescue
    error ->
      Logger.warning("always-on seats not read: #{Exception.message(error)}")
      %{"limit" => 0, "revision" => 0}
  end

  @doc """
  Sets the always-on seats of `quota_tenant` (0..#{SalixStore.CodingSandboxes.always_on_max()}).
  `expected_revision:` applies it only at that revision
  (`{:error, {:revision_conflict, current}}`); `command_id:` answers a retry
  of the same write (`SalixStore.CodingSandboxes.put_always_on_limit/3`).
  Answers `{:ok, %{"limit", "revision", "previous_limit"}}` or
  `{:error, :invalid_limit}`. A lower limit stops nothing.
  """
  def put_limit(quota_tenant, limit, opts \\ []),
    do: Store.put_always_on_limit(quota_tenant, limit, opts)

  @doc """
  The always-on seats of `quota_tenant` in use: `limit`, `revision`,
  `occupied`, and `workloads`, each with `workload_id`, `kind`,
  `group_id`, `state`, `keepalive_until` and `started_at` (ISO 8601) and
  `task_count`. No Task content.
  """
  def usage(quota_tenant) when is_binary(quota_tenant) do
    usage = Store.always_on_usage(quota_tenant)

    %{
      "limit" => usage["limit"],
      "revision" => usage["revision"],
      "occupied" => usage["occupied"],
      "workloads" =>
        Enum.map(usage["workloads"], fn w ->
          %{
            "workload_id" => w.workload_id,
            "kind" => w.kind,
            "group_id" => w.group_id,
            "state" => w.state,
            "keepalive_until" => iso(w.keepalive_until),
            "started_at" => iso(w.started_at),
            "task_count" => w.task_count
          }
        end)
    }
  end

  @doc """
  Releases every keepalive lease on sandbox `workload_id` of quota tenant
  `quota_tenant`, and checks its Tasks at once; the sandbox runs on and
  stops by its usual idle rules. Answers `{:ok, released}` (the unexpired
  leases released) or `{:error, :not_found}` for a sandbox that holds no
  seat of `quota_tenant`.

  `command_id:` makes it a Comma Admin command's release: under the
  command's lock, the release and its receipt
  (`SalixStore.CodingSandboxes.command_receipt/2`) commit in one
  transaction, and the same `command_id` answers the receipt again and
  releases nothing. A command whose answer was lost converges on retry and
  never releases a lease granted after it.
  """
  def release_workload(quota_tenant, workload_id, opts \\ [])
      when is_binary(quota_tenant) and is_binary(workload_id) do
    case Keyword.get(opts, :command_id) do
      command_id when is_binary(command_id) ->
        release_once(quota_tenant, workload_id, command_id)

      _ ->
        release_seat(quota_tenant, workload_id)
    end
  end

  defp release_seat(quota_tenant, workload_id) do
    with {:ok, workload} <- Store.get(workload_id),
         true <- Store.seat_of?(workload, quota_tenant) do
      if Store.shared?(workload),
        do: release_leases(workload),
        else: release_isolated(workload)
    else
      _ -> {:error, :not_found}
    end
  end

  defp release_once(quota_tenant, workload_id, command_id) do
    result =
      SalixStore.Repo.transaction(fn ->
        Store.lock_scope(quota_tenant, "admin_sandbox_cmd:" <> command_id)

        case Store.command_receipt(quota_tenant, command_id) do
          %{"released" => released} ->
            released

          _ ->
            released = release_locked!(quota_tenant, workload_id)
            :ok = Store.put_command_receipt(quota_tenant, command_id, %{"released" => released})
            released
        end
      end)

    case result do
      {:ok, released} ->
        poke()
        {:ok, released}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # In the caller's transaction, under the Workload's row lock: every write
  # below is decided under that lock and none rolls back on its own, so the
  # receipt commits with the release.
  defp release_locked!(quota_tenant, workload_id) do
    workload = Store.lock_workload(workload_id)

    if is_nil(workload) or not Store.seat_of?(workload, quota_tenant),
      do: SalixStore.Repo.rollback(:not_found)

    cond do
      Store.shared?(workload) ->
        {:ok, released} = Store.release_keepalives(workload, now_ms())

        {:ok, _} =
          Store.next_shared_check(
            workload.id,
            workload.generation,
            DateTime.to_iso8601(SystemsClock.utc_now())
          )

        released

      isolated_lease?(workload, nil) ->
        {:ok, _} = Store.update(workload.id, fn w -> {:ok, released_isolated(w.spec)} end)
        1

      true ->
        0
    end
  end

  @doc """
  Releases the keepalive lease of Task `conversation` in Group `group`, when
  its sandbox holds a seat of `quota_tenant`. Answers as `set/4` does, or
  `{:error, :not_found}`.
  """
  def release_task(quota_tenant, group, conversation)
      when is_binary(quota_tenant) and is_binary(group) and is_binary(conversation) do
    with {:ok, record} <- group_record(group),
         {:ok, task} <- task(record, conversation) do
      if Store.seat_of?(task, quota_tenant),
        do: write_lease(task, @released),
        else: {:error, :not_found}
    end
  end

  # Under the row lock: only a running sandbox's unexpired lease is released,
  # with `generation` only while it still runs that generation.
  defp release_isolated(workload, generation \\ nil) do
    case Store.update(workload.id, fn w ->
           if isolated_lease?(w, generation),
             do: {:ok, released_isolated(w.spec)},
             else: {:error, :no_lease}
         end) do
      {:ok, _} ->
        poke()
        {:ok, 1}

      {:error, :no_lease} ->
        {:ok, 0}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp isolated_lease?(w, generation) do
    w.spec["state"] in ["starting", "ready"] and held?(w.spec) and
      (is_nil(generation) or w.generation == generation)
  end

  defp released_isolated(spec),
    do: spec |> Map.merge(@released) |> Map.put("next_check_at", iso_in(0))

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
      release_leases(workload)
    end
  end

  defp release_leases(workload, generation \\ nil) do
    with {:ok, released} <- Store.release_keepalives(workload, now_ms(), generation) do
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

  Answers `{:ok, workload}` (as written), `{:refused, workload, reason}`
  when the fee control refused deterministically, or `{:stale, workload}`
  when leases were released and the run checked is no longer the one that
  runs: the next run's own check takes over.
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

      # A seat holder whose time is no longer charged to credits keeps
      # running for its other work: only its leases go, and the usual idle
      # rules apply at once.
      {:error, {:billing_unavailable, %{reason: "keepalive_requires_metered_billing"}}} ->
        Logger.warning("a sandbox's keepalive was released: its time is not metered")

        if Store.shared?(workload),
          do: release_leases(workload, workload.generation),
          else: release_isolated(workload, workload.generation)

        # The run checked goes on only while it is still this one, ready.
        case Store.get(workload.id) do
          {:ok, %{generation: generation, spec: %{"state" => "ready"}} = live}
          when generation == workload.generation ->
            {:ok, live}

          _other_run ->
            {:stale, workload}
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

  defp group_record(group) do
    case SalixIM.GroupDirectory.get_group(group) do
      {:ok, %{"tenant_id" => tenant} = record} when is_binary(tenant) ->
        {:ok, Map.put(record, "group_id", group)}

      _ ->
        {:error, :no_sandbox}
    end
  end

  defp iso(nil), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp iso_in(ms), do: iso(now_ms() + ms)
  defp now_ms, do: SystemsClock.system_time(:millisecond)
end
