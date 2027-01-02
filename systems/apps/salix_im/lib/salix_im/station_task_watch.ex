defmodule SalixIM.StationTaskWatch do
  @messages_window 50

  @moduledoc """
  Says when a Task that runs on a station (`runs_on`: the Group's Cloud VM or
  a person's desktop station) has a delegation its Worker has not answered,
  and reminds and reports a Worker Session that stopped there without one.

  Such a Task's Worker is a Session of the station, not of Salix
  (`SalixIM.Ports.TaskStations`). `SalixIM.TaskWorkerWatch` subscribes to a
  Worker Session that never reports anything, so a station that was never
  given the Task, lost its connection, or whose Cloud VM never came up leaves
  the Router's `wait_for` to time out and the person to ask. This actor
  observes from the Task's Messages and the station's standing, and, once
  the station has the delegation, asks it where its Session stands
  (`task.status`): a turn that runs is waited for, a Session that sits idle
  without a reply is reminded once and then reported to the Router, and a
  runtime that cannot start a turn is reported to the Router at once. The
  reminder and the report are the Messages `SalixIM.TaskWorkerWatch` writes
  for a Worker inside Salix (`task_worker_nudge`, `task_worker_stopped`), so
  the Router is woken the same way. It logs one `station_task_stalled` event
  per delegation and stage, counted by
  `salix.station_tasks.stalled.total{phase, kind}` (the stage, and the kind of
  station: `cloud_vm`, `sandbox` or `device`), and one `station_task_recovered`
  when a reported delegation is answered after all. Every answered delegation
  records `salix.station_tasks.first_reply.seconds{kind}`. The log-based alert
  `comma_alerting:station_task_stalled` fires for the Group's Cloud VM and for
  a Task's sandbox on the stages that are failures; a desktop station that
  goes away is its owner closing a laptop, logged and counted only.

  It also covers the opposite gap for such a Task: a Worker that published a
  result, after which the Router ended its turn and left the Task `active`.
  `SalixIM.TaskWorkerWatch` tells the Router of that for a Worker inside
  Salix, from its Session's activity; a station's Session reports none there.
  Here, once the station's Session is no longer running after the result and
  the Router's Session has stopped after it, the Router gets the same one
  `task_status_pending` Message per Worker result.

  ## Protocol assumptions (no formal model; see systems/AGENTS.md)

    * A delegation is the latest Message in the Task the Worker was given
      (`SalixIM.TaskWorkerWatch` keys its decisions the same way): addressed
      to the Worker, not authored by it, not a watch Message. Its `seq` is the
      epoch. It is answered once a Worker-authored Message has a `seq` above
      it; the first such Message is the reply the wait is measured to. A
      Message of milestones alone (`SalixIM.ConversationMilestone`) answers
      nothing.
    * A Task is watched only while it is `active` and its Worker is a
      station's (`SalixIM.TaskConversationInput.station_worker?/1`). Leaving
      `active` stamps `run_ended_seq` on the Task record; a reopened round
      ignores Messages and obligations at or below `run_ended_seq`, and clamps
      any remaining wait start to `run_started_at`. The port's
      `standing/2` confirms at every check; `:not_station` ends the watch
      (telling the Router first when a delegation is unanswered, below), and
      a standing that cannot be read is asked again, never taken for a stage.
    * The only state outside the Task is the timer of the unanswered
      delegation and the stages reported for it. A restarted actor rebuilds
      the delegation from the Messages: one younger than `stale_ms` may be
      reported once more, one older is left alone (logged as
      `station_task_stale`), and no first reply is recorded for a delegation
      this actor did not wait for.
    * Bound: a Message costs the owner's cast with the Message itself, no
      read. Reads happen at reconcile (the Task record and its last
      #{@messages_window} Messages) and at each timer firing (the same, plus
      the station's standing and, once it has the delegation, one
      `task.status` request), every `recheck_ms` until the delegation is
      answered or the Task leaves `active`. One timer per active station
      Task with an unanswered delegation. No scan over Tasks, no poll of the
      station. A delegation older than the Message window is still waited
      for: a Worker Message in the window answers it.
    * Stages, from the standing: `vm_not_ready` (the Group's Cloud VM is not
      `ready`, or the Group has no Cloud VM Workload), `station_offline` (the
      station's connector is not connected), `not_given` (the station was not
      given the delegation yet). With the delegation at the station, from its
      Session's status: `running` (a turn runs, or the agent waits on work it
      started: not a stall, logged once as `station_task_running` past
      `running_ms`, never reminded), `idle_no_reply` (nothing runs and
      nothing is pending, or the station has no Session of the Task any
      more: a Worker that stopped without a result), `cannot_start` (Messages
      are pending but its runtime does not start). `given_no_reply` is what
      is left when the station cannot say: not connected after all, no answer
      in time, a station from before `task.status`, or one that is idle with
      Messages pending (held, not handed to its Session). Each stage has a
      threshold (`:station_task_watch` config), measured from the delegation.
      A waiting stage is reported once per delegation, when the delegation
      is at least that old. `vm_not_ready` of the Group's Cloud VM also tells
      the Router then (`task_worker_stopped`, reason `vm_not_ready`): a Task
      made or given a Message while the VM slept is kept for it and the VM
      woken (`SalixWeb.StationTasks`), and nothing else says when the VM did
      not come up in its wake budget; a coding sandbox posts its own
      `sandbox_notice` (staged without waking the Router; Home reporting is
      tracked separately).
      `station_left` has no threshold: the port's
      `standing/2` finds no station in the Task any more (it answered `gone`
      to what it was given, its Sessions of the Task ended; or it never
      joined). Nothing will answer the delegation. Where the Task runs is on
      its record (`runs_on`), so a station that left is still reported under
      its place.
    * Per epoch: at most one reminder (`task_worker_nudge`, to the Worker,
      so the station's Session runs a turn on it), then at most one Router
      notification (`task_worker_stopped`). Both are appended with the same
      epoch-keyed idempotency keys as `SalixIM.TaskWorkerWatch`, and whether
      each was sent is read from the Messages, so a crash between the
      decision and the append cannot double-send and a restarted actor
      decides the same. The reminder goes once the delegation and the idle
      Session are both `idle_no_reply_ms` old; the notification once, after
      the reminder, the Session is idle that long again without a reply
      (idleness as the station measures it, a duration: the clocks need not
      agree). A
      Session that `cannot_start` is not reminded (it would only add to what
      is pending): the Router is told once the stage is `cannot_start_ms`
      old, or at once when the last failure reads as a sign-in, quota or
      billing problem. A station that left while the delegation is
      unanswered is told to the Router at once (`station_left`), unless a
      notification for the epoch was sent already (its Session was reported
      idle before it left, or this actor restarted after telling), and this
      wait ends with it (a later delegation is waited for again); a Task
      whose delegation was answered, or that had none, ends quietly as it
      always did. `idle_no_reply`, `cannot_start`
      and `station_left` are reported as stalls when the Router is told, not
      when the reminder goes: a reminder that works is no incident; with no
      Router participant to tell, the stall is reported all the same. A stage
      is not done until its Message is durably appended: a failed append is
      retried on a short timer, at most `@max_attempts` times, then checked
      again after `recheck_ms`. Never reminded: a Session that is `running`.
    * A Worker result is the latest Worker reply above the latest
      delegation (a sandbox notice is none). While the Router decides the
      Task's status (`SalixIM.TaskWorkerWatch.router_decides_status?/1`, and
      no Loop runs), it is checked a grace (`task_worker_watch_grace_ms`)
      after it was published: the Task still `active`, the result still the
      latest, the station's Session not running and holding nothing, and the
      Router's Session `stopped` at or after the result's second. Then the
      Router is told once (`task_status_pending`, keyed to the result's seq,
      as `SalixIM.TaskWorkerWatch` keys it). A station that cannot say
      counts as idle once the result is `idle_no_reply_ms` old. A Router that
      is busy is checked again a grace later, a Session that runs after
      `recheck_ms`; a new delegation, another result or a Task that leaves
      `active` ends the check. One timer per active station Task with such a
      result; whether the Router was told is read from the Messages.
    * A Worker's child Task that reports to its parent Task
      (`report_to: "parent_task"`, `SalixIM.ChildTaskReport`) has a silent
      Router. Each Router notification above is told first to the parent
      Task's Worker, keyed to the epoch, and then recorded in the child Task
      as the same notification to its Router, which delivers it to nobody;
      no `task_status_pending` is checked for: the child Task goes into
      review when its sandbox's turn ends.
    * A Task made from another person's Task Request
      (`SalixIM.TaskRequestTask`) has a silent Router too. Its Worker result
      is checked as above, without the Router's Session: once the station's
      Session is done with it, the Task goes into review by itself
      (`SalixIM.ConversationActor.child_result_ready/2`, fenced to the
      Messages read). Each Router notification above, except a recoverable
      stall (`cannot_start`, `vm_not_ready`), first fails the Task.
    * A failure inside this actor is logged and the check is made again; it
      never stops the Task's owner.
  """

  alias SystemsRuntime.Proc

  use SystemsRuntime.Server

  alias SalixIM.Ports.{SessionActivity, TaskStations}

  alias SalixIM.{
    ConversationActor,
    ConversationMessage,
    Conversations,
    TaskConversationInput,
    TaskRequestTask,
    TaskWorkerWatch
  }

  require Logger

  @defaults [
    vm_not_ready_ms: :timer.minutes(10),
    station_offline_ms: :timer.minutes(10),
    not_given_ms: :timer.minutes(10),
    given_no_reply_ms: :timer.minutes(30),
    running_ms: :timer.hours(2),
    idle_no_reply_ms: :timer.minutes(10),
    cannot_start_ms: :timer.minutes(10),
    recheck_ms: :timer.minutes(10),
    stale_ms: :timer.hours(24),
    pending_review_poll_ms: 2_000
  ]
  @thresholds %{
    vm_not_ready: :vm_not_ready_ms,
    station_offline: :station_offline_ms,
    not_given: :not_given_ms,
    given_no_reply: :given_no_reply_ms,
    running: :running_ms,
    idle_no_reply: :idle_no_reply_ms,
    cannot_start: :cannot_start_ms
  }
  @waiting_stages [:vm_not_ready, :station_offline, :not_given, :given_no_reply]
  @stalled_event "station_task_stalled"
  @recovered_event "station_task_recovered"
  @stale_event "station_task_stale"
  @running_event "station_task_running"
  @nudged_event "station_task_nudged"
  @max_attempts 5
  @retry_base_ms 2_000
  # A start failure that reads as the station's sign-in, quota or billing: a
  # reminder would only bounce, and the Router is told at once. Narrow on
  # purpose: a passing error (overloaded, a context or max tokens limit) is
  # left to `cannot_start_ms`.
  @blocking_failure ~r/auth|login|logged|credential|invalid.?token|token (has )?expired|token runs out|unauthori[sz]ed|forbidden|quota|rate.?limit|usage limit|insufficient|billing|credit/i

  defstruct owner: nil,
            capability: nil,
            group_id: nil,
            conversation_id: nil,
            # Set while the Task is a station's and active.
            worker_agent_id: nil,
            worker_participant_id: nil,
            worker_participant_ids: [],
            worker_obligations: %{},
            delegator_agent_id: nil,
            # The Router while the Task's Loop runs: its notes are no delegations.
            loop_router_agent_id: nil,
            # A Worker's child Task that reports to its parent Task
            # (`SalixIM.ChildTaskReport`): its stalls go to the parent Task's
            # Worker, and its silent Router is never asked for a status.
            report_to_parent?: false,
            # A Task made from another person's Task Request
            # (`SalixIM.TaskRequestTask`): its silent Router is never asked
            # for a status; the Task goes into review by itself once the
            # station's Session is done with a result, and fails when the
            # Worker stops without one.
            self_review?: false,
            # A proactive reflection Task (`SalixIM.Conversations.proactive_reflection_task?/1`):
            # a quiet exit settles directly to `"completed"`/`"failed"` without
            # nudging or waking the Router, while a Worker reply hands back normally.
            proactive_reflection?: false,
            preset_reflection?: false,
            # The latest Message seq the current stop was judged on: such a
            # Task fails only while it is still its latest
            # (`SalixIM.TaskRequestTask.stopped/4`).
            judged_tail: nil,
            run_started_at: nil,
            run_ended_seq: nil,
            # Where the Task runs (`:cloud_vm` or `:device`): from the Task
            # record's `runs_on`, or, for a Task from before it was kept
            # there, from the last standing read or Worker reply. What a
            # station that left is reported under.
            place: nil,
            # The latest delegation without a Worker reply: its `epoch` (seq),
            # `at` (ms), the stages `reported` for it with the `place` and
            # `vm_status` of the last report, its `timer` and `token`, failed
            # `attempts` at the watch Message due, and whether it was already
            # `stale` when found.
            pending: nil,
            # A Worker result the Router has not decided the Task's status
            # on: its `result_seq`, `at` (ms), `timer`, `token` and
            # failed `attempts` at the Message.
            review: nil,
            # Multi-session coding Task async `ready_for_review` settlement:
            # %{declared_seq, membership_revision, timer, token}.
            pending_review: nil

  def start_link(opts), do: SystemsRuntime.Server.start_link(__MODULE__, opts)

  @doc "Re-read the Task: watch it while it is active and runs on a station."
  def reconcile(pid, capability),
    do: SystemsRuntime.Server.cast(pid, {:reconcile, Proc.self(), capability})

  @doc """
  `message` was added to the Task: a delegation may be answered, or a new one
  made. The Message record itself, so the watch reads nothing for it.
  """
  def appended(pid, capability, message),
    do: SystemsRuntime.Server.cast(pid, {:appended, Proc.self(), capability, message})

  @doc false
  def stalled_event, do: @stalled_event
  @doc false
  def recovered_event, do: @recovered_event
  @doc false
  def stale_event, do: @stale_event
  @doc false
  def running_event, do: @running_event
  @doc false
  def nudged_event, do: @nudged_event

  @doc false
  # The stage thresholds; a value of another shape keeps the default.
  def config do
    configured =
      :salix_im
      |> SystemsRuntime.get_env(:station_task_watch, [])
      |> Enum.filter(fn
        {key, ms} -> Keyword.has_key?(@defaults, key) and is_integer(ms) and ms >= 0
        _other -> false
      end)

    Keyword.merge(@defaults, configured)
  end

  @impl true
  def init(opts) do
    {:ok,
     %__MODULE__{
       owner: Keyword.fetch!(opts, :owner),
       capability: Keyword.fetch!(opts, :capability),
       group_id: Keyword.fetch!(opts, :group_id),
       conversation_id: Keyword.fetch!(opts, :conversation_id)
     }}
  end

  @impl true
  def handle_cast(
        {:reconcile, owner, capability},
        %{owner: owner, capability: capability} = state
      ),
      do: {:noreply, guarded(state, fn -> do_reconcile(state) end)}

  # A Task that is not a station's costs nothing per Message.
  def handle_cast(
        {:appended, owner, capability, message},
        %{owner: owner, capability: capability, worker_agent_id: worker_agent_id} = state
      )
      when is_binary(worker_agent_id),
      do: {:noreply, guarded(state, fn -> apply_message(state, message) end)}

  def handle_cast(_request, state), do: {:noreply, state}

  @impl true
  def handle_info(
        {:station_task_timeout, epoch, token},
        %{pending: %{epoch: epoch, token: token} = pending} = state
      ) do
    state = %{state | pending: %{pending | timer: nil, token: nil}}
    {:noreply, guarded(state, fn -> check(state) end)}
  end

  def handle_info(
        {:station_task_review, result_seq, token},
        %{review: %{result_seq: result_seq, token: token} = review} = state
      ) do
    state = %{state | review: %{review | timer: nil, token: nil}}
    {:noreply, guarded_review(state, fn -> review_check(state) end)}
  end

  def handle_info(
        {:station_task_pending_review, declared_seq, membership_revision, token},
        %{
          pending_review:
            %{declared_seq: declared_seq, membership_revision: membership_revision, token: token} =
              pr
        } = state
      ) do
    state = %{state | pending_review: %{pr | timer: nil, token: nil}}
    {:noreply, guarded_pending_review(state, fn -> pending_review_check(state) end)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # An observer's failure is its own: logged, and the delegation is checked
  # again, with the Task's owner none the wiser.
  defp guarded(state, fun) do
    fun.()
  rescue
    error -> failed(state, Exception.message(error))
  catch
    kind, reason -> failed(state, Exception.format_banner(kind, reason))
  end

  defp failed(state, what) do
    Logger.warning(
      "station task watch #{state.conversation_id} failed and checks again: #{what}",
      event: "station_task_watch_failed",
      component: "salix_im",
      group_id: state.group_id,
      conversation_id: state.conversation_id
    )

    case state.pending do
      %{timer: nil, stale: false} = pending -> arm(state, pending, config()[:recheck_ms])
      _ -> state
    end
  end

  # -- reconcile ---------------------------------------------------------------

  defp do_reconcile(state) do
    case ConversationActor.get_conversation(state.owner) do
      {:ok, %{"kind" => "agent_task", "status" => "active"} = conversation} ->
        watch(state, conversation)

      {:ok, _conversation} ->
        unwatch(state)

      {:error, :not_found} ->
        unwatch(state)

      {:error, _reason} ->
        state
    end
  end

  defp watch(state, conversation) do
    with worker_agent_id when is_binary(worker_agent_id) and worker_agent_id != "" <-
           conversation["task_worker_agent_id"],
         {:ok, primary, worker_pids} <- resolve_station_workers(state.owner, worker_agent_id) do
      %{
        state
        | worker_agent_id: worker_agent_id,
          worker_participant_id: primary["participant_id"],
          worker_participant_ids: worker_pids,
          worker_obligations:
            get_in(conversation, ["metadata", "worker_obligations"])
            |> TaskConversationInput.run_obligations(conversation["run_ended_seq"])
            |> active_worker_obligations(worker_pids),
          delegator_agent_id: conversation["created_by_agent_id"],
          loop_router_agent_id:
            if(SalixIM.TaskLoop.loop_runs?(conversation),
              do: conversation["created_by_agent_id"]
            ),
          report_to_parent?: SalixIM.ChildTaskReport.reports_to_parent?(conversation),
          self_review?: Conversations.task_request_task?(conversation),
          proactive_reflection?: Conversations.proactive_reflection_task?(conversation),
          preset_reflection?: Conversations.preset_reflection_task?(conversation),
          run_started_at: conversation["run_started_at"],
          run_ended_seq: conversation["run_ended_seq"],
          place:
            device_place(get_in(conversation, ["runs_on", "device_id"]), state) || state.place
      }
      |> sync_pending_review(conversation)
      |> observe(conversation)
    else
      _ -> unwatch(state)
    end
  end

  defp resolve_station_workers(owner, worker_agent_id) do
    case ConversationActor.task_worker_identities(owner) do
      {:ok, %{"workers" => [_ | _] = workers} = roster} ->
        primary =
          roster["primary"] ||
            Enum.find(workers, &SalixIM.TaskSessionSlots.primary_worker?/1) ||
            hd(workers)

        station_identity? = fn p ->
          TaskConversationInput.station_worker?(
            Map.merge(%{"actor_type" => "agent", "role_label" => "worker"}, p)
          )
        end

        if station_identity?.(primary) do
          pids =
            workers
            |> Enum.filter(station_identity?)
            |> Enum.map(& &1["participant_id"])
            |> Enum.filter(&(is_binary(&1) and &1 != ""))
            |> Enum.uniq()

          pids =
            if is_binary(primary["participant_id"]) and primary["participant_id"] != "",
              do: Enum.uniq([primary["participant_id"] | pids]),
              else: pids

          {:ok, primary, pids}
        else
          :not_station
        end

      _ ->
        with {:ok, worker} <- ConversationActor.get_agent_participant(owner, worker_agent_id),
             true <- TaskConversationInput.station_worker?(worker) do
          pid = worker["participant_id"]
          pids = if is_binary(pid) and pid != "", do: [pid], else: []
          {:ok, worker, pids}
        else
          _ -> :not_station
        end
    end
  end

  defp unwatch(state),
    do: %{
      (state
       |> end_pending_review()
       |> end_review()
       |> cancel())
      | worker_agent_id: nil,
        worker_participant_id: nil,
        worker_participant_ids: [],
        delegator_agent_id: nil,
        loop_router_agent_id: nil,
        report_to_parent?: false,
        self_review?: false,
        proactive_reflection?: false,
        preset_reflection?: false,
        run_started_at: nil,
        run_ended_seq: nil,
        place: nil,
        pending: nil
    }

  defp device_place(device, state) when is_binary(device) and device != "" do
    cond do
      device == SalixStore.RuntimeIds.cloud_vm_device_id(state.group_id) -> :cloud_vm
      SalixStore.CodingSandboxes.device?(device) -> :sandbox
      true -> :device
    end
  end

  defp device_place(_device, _state), do: nil

  # -- messages ----------------------------------------------------------------

  # A Message as the owner appended it: a Worker reply answers the delegation
  # waited for; a Message given to the Worker is a newer delegation.
  defp apply_message(state, %{"seq" => seq} = message) when is_integer(seq) do
    state
    |> apply_to_pending(message, seq)
    |> apply_to_review(message, seq)
    |> fail_on_interruption(message, seq)
  end

  # Without the record (an owner that notified with less), the Task is read.
  defp apply_message(state, _message), do: observe(state)

  # Salix's notice that a sandbox failed, was lost, was refused for billing
  # or could not start because billing did not answer
  # (`SalixWeb.StationTasks.notice/6`), or a station's `task_turn_failed`:
  # the station runs nothing more of the Task until someone writes in it. A
  # Task made from a Task request has no Router to tell, so it fails
  # (`SalixIM.TaskRequestTask.stopped/5`) while the interruption still matches.
  # A remade sandbox or a notice of another kind changes nothing.
  @terminal_interruptions ~w(sandbox_failed sandbox_lost billing billing_unavailable)

  defp terminal_interruption?(message, state) do
    if Map.get(state, :self_review?) == true do
      TaskRequestTask.terminal_interruption_reason(message) != nil
    else
      sandbox_notice?(message) and
        get_in(message, ["metadata", "sandbox_interruption"]) in @terminal_interruptions
    end
  end

  defp fail_on_interruption(%{self_review?: true} = state, message, seq) do
    case TaskRequestTask.terminal_interruption_reason(message) do
      reason when is_binary(reason) ->
        case fail_task_on_interruption(state, reason, seq, seq) do
          :stale -> observe(state)
          _ -> state
        end

      nil ->
        state
    end
  end

  defp fail_on_interruption(state, _message, _seq), do: state

  defp fail_task_on_interruption(state, reason, tail_seq, interruption_seq \\ nil) do
    opts = if is_integer(interruption_seq), do: [interruption_seq: interruption_seq], else: []

    with {:ok, conversation} <- ConversationActor.get_conversation(state.owner) do
      case TaskRequestTask.stopped(state.owner, conversation, reason, tail_seq, opts) do
        {:error, error} ->
          Logger.warning(
            "station Task #{state.conversation_id}: not failed after #{reason}: #{inspect(error)}"
          )

          {:error, error}

        other ->
          other
      end
    end
  end

  defp apply_to_pending(state, message, seq) do
    state =
      state
      |> refresh_loop_router(message)
      |> update_live_obligations(message, seq)

    cond do
      worker_reply?(message, state) ->
        case state.pending do
          %{epoch: epoch, at: at} = pending when seq > epoch ->
            # Only clear pending if this reply is not stale for the epoch,
            # satisfies it, AND no other active worker still holds a persisted
            # unanswered obligation.
            if not (Map.get(state, :self_review?) == true and
                      TaskRequestTask.stale_for_epoch?(message, epoch)) and
                 reply_satisfies_pending?(message, pending, state) and
                 map_size(state.worker_obligations) == 0,
               do: answered(state, epoch, at, message),
               else: state

          _ ->
            state
        end

      delegation?(message, state) ->
        case state.pending do
          %{epoch: epoch} when seq <= epoch ->
            state

          _ ->
            ensure_pending(
              state,
              seq,
              timestamp_ms(message["created_at"]) || now(),
              message["message_id"],
              obligated_worker_pids(message, state)
            )
        end

      true ->
        state
    end
  end

  defp update_live_obligations(state, message, seq) do
    worker_pids = state_worker_pids(state)

    if length(worker_pids) <= 1 do
      state
    else
      obs = state.worker_obligations || %{}
      author_pid = message["participant_id"]

      obs =
        if worker_reply?(message, state) and is_binary(author_pid) do
          case Map.get(obs, author_pid) do
            nil ->
              obs

            existing_ob ->
              case normalize_obligation(existing_ob) do
                %{"seq" => ob_seq} ->
                  if reply_clears_obligation?(message, ob_seq, state),
                    do: Map.delete(obs, author_pid),
                    else: obs

                nil ->
                  Map.delete(obs, author_pid)
              end
          end
        else
          obs
        end

      obs =
        if delegation?(message, state) do
          case obligated_worker_pids(message, state) do
            [_ | _] = targets ->
              record = %{
                "seq" => seq,
                "at" => timestamp_ms(message["created_at"]) || now(),
                "message_id" => message["message_id"]
              }

              Enum.reduce(targets, obs, &Map.put(&2, &1, record))

            _ ->
              obs
          end
        else
          obs
        end

      %{state | worker_obligations: obs}
    end
  end

  defp active_worker_obligations(%{} = obs, worker_pids) when is_list(worker_pids) do
    allowed = MapSet.new(worker_pids)

    obs
    |> Enum.reduce(%{}, fn {pid, raw}, acc ->
      if MapSet.member?(allowed, pid) do
        case normalize_obligation(raw) do
          %{} = normalized -> Map.put(acc, pid, normalized)
          nil -> acc
        end
      else
        acc
      end
    end)
  end

  defp active_worker_obligations(_obs, _worker_pids), do: %{}

  defp normalize_obligation(%{"seq" => seq} = map) when is_integer(seq) and seq > 0 do
    %{
      "seq" => seq,
      "at" => map["at"],
      "message_id" => map["message_id"]
    }
  end

  defp normalize_obligation(seq) when is_integer(seq) and seq > 0 do
    %{"seq" => seq, "at" => nil, "message_id" => nil}
  end

  defp normalize_obligation(_), do: nil

  defp reply_clears_obligation?(message, ob_seq, state) do
    multi? = length(state_worker_pids(state)) > 1

    seq(message) > ob_seq and worker_reply?(message, state) and
      case get_in(message, ["metadata", "answered_through_seq"]) do
        n when is_integer(n) -> ob_seq <= n
        _ -> not multi?
      end
  end

  # A Worker result is checked on; a newer delegation asks for a new one.
  # A sandbox that ended the Task's work takes back a result checked on before it.
  # For tracked `self_review?` Tasks, `ConversationActor`'s `metadata.task_request`
  # is the single authoritative source of the review candidate so late stale-epoch
  # messages can never overwrite or clear a valid current-epoch candidate.
  defp apply_to_review(%{self_review?: true} = state, message, seq) do
    case ConversationActor.get_conversation(state.owner) do
      {:ok, %{"kind" => "agent_task", "status" => "active"} = conversation} ->
        if TaskRequestTask.tracked?(conversation) do
          case {TaskRequestTask.active_interruption(conversation),
                TaskRequestTask.active_pending_result(conversation)} do
            {nil, {result_seq, result_at}} ->
              begin_review(state, result_seq, result_at || now())

            _ ->
              end_review(state)
          end
        else
          apply_to_review_window(state, message, seq)
        end

      {:ok, _conversation} ->
        unwatch(state)

      {:error, :not_found} ->
        unwatch(state)

      {:error, _reason} ->
        apply_to_review_window(state, message, seq)
    end
  end

  defp apply_to_review(state, message, seq), do: apply_to_review_window(state, message, seq)

  defp apply_to_review_window(state, message, seq) do
    cond do
      terminal_interruption?(message, state) ->
        end_review(state)

      Map.get(state, :self_review?) == true and TaskRequestTask.run_blocked_message?(message) ->
        observe(state)

      result?(message, state) ->
        stale? =
          Map.get(state, :self_review?) == true and
            case state.pending do
              %{epoch: epoch} -> TaskRequestTask.stale_for_epoch?(message, epoch)
              nil -> TaskRequestTask.source_seq(message) == 0
            end

        if stale?,
          do: state,
          else: begin_review(state, seq, timestamp_ms(message["created_at"]) || now())

      delegation?(message, state) ->
        end_review(state)

      true ->
        state
    end
  end

  defp observe(state) do
    case ConversationActor.get_conversation(state.owner) do
      {:ok, %{"kind" => "agent_task", "status" => "active"} = conversation} ->
        observe(state, conversation)

      {:ok, _conversation} ->
        unwatch(state)

      {:error, :not_found} ->
        unwatch(state)

      {:error, _reason} ->
        state
    end
  end

  defp observe(state, conversation) do
    case read_messages(state) do
      {:ok, messages} ->
        if state.self_review? and TaskRequestTask.tracked?(conversation) do
          observe_tracked(state, conversation, messages)
        else
          state
          |> settle(messages, conversation)
          |> review_from(messages)
          |> fail_on_latest(messages)
        end

      {:error, _reason} ->
        state
    end
  end

  defp observe_tracked(state, conversation, messages) do
    case TaskRequestTask.active_interruption(conversation) do
      %{"reason" => reason, "seq" => iseq} ->
        state = state |> settle(messages, conversation) |> end_review()
        _ = fail_task_on_interruption(state, reason, conversation["message_tail_seq"] || 0, iseq)
        state

      nil ->
        case TaskRequestTask.active_pending_result(conversation) do
          {result_seq, result_at} ->
            state
            |> settle(messages, conversation)
            |> begin_review(result_seq, result_at || now())

          nil ->
            state = state |> settle(messages, conversation) |> end_review()

            case {state.pending, TaskRequestTask.active_pending_epoch(conversation)} do
              {nil, epoch} when is_integer(epoch) ->
                ensure_pending(
                  state,
                  epoch,
                  timestamp_ms(conversation["updated_at"]) || now(),
                  nil
                )

              _ ->
                state
            end
        end
    end
  end

  # Legacy fallback for pre-upgrade untracked Tasks: a Watch that starts after
  # a terminal sandbox notice, or re-observes after a live :stale fence, still
  # fails the Task while no newer delegation or Worker result superseded it.
  defp fail_on_latest(%{self_review?: true} = state, [_ | _] = messages) do
    case latest_terminal_interruption(messages, state) do
      {reason, tail} when tail > 0 ->
        _ = fail_task_on_interruption(state, reason, tail)
        state

      _ ->
        state
    end
  end

  defp fail_on_latest(state, _messages), do: state

  defp latest_terminal_interruption(messages, state) do
    messages = TaskConversationInput.run_messages(messages, Map.get(state, :run_ended_seq))

    epoch =
      messages
      |> Enum.filter(&delegation?(&1, state))
      |> Enum.map(&seq/1)
      |> Enum.max(fn -> 0 end)

    interruption =
      messages
      |> Enum.filter(fn m ->
        seq(m) > epoch and terminal_interruption?(m, state) and
          not (Map.get(state, :self_review?) == true and
                 TaskRequestTask.stale_for_epoch?(m, epoch))
      end)
      |> Enum.max_by(&seq/1, fn -> nil end)

    case interruption do
      nil ->
        nil

      message ->
        interruption_seq = seq(message)

        if Enum.any?(messages, &(seq(&1) > interruption_seq and result?(&1, state))) do
          nil
        else
          {TaskRequestTask.terminal_interruption_reason(message), tail_seq(messages)}
        end
    end
  end

  defp read_messages(state) do
    Conversations.list_group_conversation_messages(
      state.group_id,
      state.conversation_id,
      tail: @messages_window
    )
  end

  @doc false
  def settle(state, messages, task) do
    case decide_check(messages, state, task) do
      :quiet ->
        %{cancel(state) | pending: nil}

      :none ->
        beyond_window(state, messages)

      {:answered, epoch, at, reply} ->
        answered(state, epoch, at, reply)

      {:unanswered, epoch, at, message_id} ->
        delegation = Enum.find(messages, &(seq(&1) == epoch))
        ensure_pending(state, epoch, at, message_id, obligated_worker_pids(delegation, state))
    end
  end

  # No delegation in the window. One waited for that is older than the
  # window is answered by a Worker Message in it, or still waited for; with
  # the window reaching its seq, there is none to wait for.
  defp beyond_window(%{pending: %{epoch: epoch, at: at} = pending} = state, messages) do
    oldest = messages |> Enum.map(&seq/1) |> Enum.min(fn -> nil end)

    if is_integer(oldest) and oldest > epoch do
      case first_worker_reply(messages, epoch, state, Map.get(pending, :obligated_pids)) do
        nil -> state
        reply -> answered(state, epoch, at, reply)
      end
    else
      %{cancel(state) | pending: nil}
    end
  end

  defp beyond_window(state, _messages), do: %{cancel(state) | pending: nil}

  @doc false
  # `:none` (no delegation in the window), `{:unanswered, epoch, at_ms, message_id}` or
  # `{:answered, epoch, at_ms, reply}` for the Task's recent Messages.
  # Evaluates EVERY delegation in the window against its frozen obligated worker(s)
  # so a newer delegation to another slot never masks an unanswered obligation.
  def decide(messages, state) when is_list(messages) do
    run_ended_seq = Map.get(state, :run_ended_seq)

    clamp_start =
      if is_integer(run_ended_seq) and run_ended_seq > 0,
        do: Map.get(state, :run_started_at),
        else: nil

    messages = TaskConversationInput.run_messages(messages, run_ended_seq)

    delegations =
      messages
      |> Enum.filter(&delegation?(&1, state))
      |> Enum.sort_by(&seq/1, :desc)

    persisted_unanswered =
      (Map.get(state, :worker_obligations) || %{})
      |> TaskConversationInput.run_obligations(run_ended_seq)
      |> active_worker_obligations(state_worker_pids(state))
      |> Enum.reject(fn {pid, %{"seq" => ob_seq}} ->
        Enum.any?(messages, fn m ->
          m["participant_id"] == pid and reply_clears_obligation?(m, ob_seq, state)
        end)
      end)
      |> Enum.max_by(fn {_pid, %{"seq" => ob_seq}} -> ob_seq end, fn -> nil end)

    case {delegations, persisted_unanswered} do
      {[], nil} ->
        :none

      {[], {_pid, %{"seq" => ob_seq, "at" => ob_at, "message_id" => ob_mid}}} ->
        at =
          (timestamp_ms(ob_at) || now())
          |> TaskConversationInput.clamp_wait_start(clamp_start)

        {:unanswered, ob_seq, at, ob_mid}

      {[latest | _], _} ->
        case Enum.find(delegations, &(not delegation_answered?(messages, &1, state))) do
          nil ->
            case persisted_unanswered do
              {_pid, %{"seq" => ob_seq, "at" => ob_at, "message_id" => ob_mid}} ->
                at =
                  (timestamp_ms(ob_at) || now())
                  |> TaskConversationInput.clamp_wait_start(clamp_start)

                {:unanswered, ob_seq, at, ob_mid}

              nil ->
                epoch = seq(latest)
                at = timestamp_ms(latest["created_at"]) || now()
                obligated = obligated_worker_pids(latest, state)
                reply = first_worker_reply(messages, epoch, state, obligated)
                {:answered, epoch, at, reply}
            end

          unanswered ->
            epoch = seq(unanswered)

            at =
              (timestamp_ms(unanswered["created_at"]) || now())
              |> TaskConversationInput.clamp_wait_start(clamp_start)

            {:unanswered, epoch, at, unanswered["message_id"]}
        end
    end
  end

  defp delegation_answered?(messages, delegation, state) do
    epoch = seq(delegation)

    case obligated_worker_pids(delegation, state) do
      [_ | _] = obligated ->
        Enum.all?(obligated, fn pid ->
          Enum.any?(messages, fn m ->
            m["participant_id"] == pid and reply_clears_obligation?(m, epoch, state)
          end)
        end)

      _ ->
        not is_nil(first_worker_reply(messages, epoch, state, nil))
    end
  end

  defp first_worker_reply(messages, epoch, state, obligated_pids) do
    messages
    |> Enum.filter(fn m ->
      seq(m) > epoch and worker_reply?(m, state) and
        not (Map.get(state, :self_review?) == true and TaskRequestTask.stale_for_epoch?(m, epoch)) and
        reply_matches_obligated?(m, obligated_pids, state)
    end)
    |> Enum.min_by(&seq/1, fn -> nil end)
  end

  # Returns the list of worker participant_ids obligated to answer `delegation`:
  # - `wake_reason == "all_sessions"` obligates ONLY the primary worker.
  # - Targeted `wake_targets` obligates only the targeted worker(s).
  # - Otherwise any active worker satisfies the delegation (`nil`).
  defp obligated_worker_pids(nil, _state), do: nil

  defp obligated_worker_pids(delegation, state) do
    worker_pids = state_worker_pids(state)
    wake_reason = get_in(delegation, ["metadata", "wake_reason"])
    wake_targets = get_in(delegation, ["metadata", "wake_targets"])

    cond do
      worker_pids == [] ->
        nil

      wake_reason == "all_sessions" and is_binary(state.worker_participant_id) and
          state.worker_participant_id != "" ->
        [state.worker_participant_id]

      is_list(wake_targets) ->
        targeted = Enum.filter(wake_targets, &(&1 in worker_pids))
        if targeted != [], do: targeted, else: nil

      true ->
        nil
    end
  end

  defp reply_satisfies_pending?(message, pending, state),
    do: reply_matches_obligated?(message, Map.get(pending, :obligated_pids), state)

  defp reply_matches_obligated?(_message, nil, _state), do: true
  defp reply_matches_obligated?(_message, [], _state), do: true

  defp reply_matches_obligated?(message, obligated_pids, _state) when is_list(obligated_pids) do
    pid = message["participant_id"]
    is_binary(pid) and pid != "" and pid in obligated_pids
  end

  defp seq(message), do: if(is_integer(message["seq"]), do: message["seq"], else: 0)

  # Milestones alone show the Worker at work, not a reply: they answer no one.
  # For a self-reviewing Task (`task_request_task`), non-terminal runtime notices
  # (e.g. `cloud_vm_notice` or sandbox remade `sandbox_notice`) do not satisfy a
  # pending delegation either.
  defp worker_reply?(message, state) do
    self_review? = Map.get(state, :self_review?) == true

    by_worker?(message, state) and
      not SalixIM.ConversationMilestone.only_milestones?(message["content"]) and
      not (self_review? and runtime_notice?(message) and
             not terminal_interruption?(message, state)) and
      not (self_review? and TaskRequestTask.non_reply_notice?(message))
  end

  defp by_worker?(message, state) do
    msg_pid = message["participant_id"]
    worker_pids = state_worker_pids(state)

    cond do
      is_binary(msg_pid) and msg_pid != "" and worker_pids != [] ->
        msg_pid in worker_pids

      true ->
        state.worker_agent_id != nil and message["agent_id"] == state.worker_agent_id
    end
  end

  # Given to a Station Worker, written by someone else, not passive context, and not a watch Message.
  # `wake_reason == "all_sessions"` obligates ONLY the primary worker.
  defp delegation?(message, state) do
    worker_pids = state_worker_pids(state)
    wake_reason = get_in(message, ["metadata", "wake_reason"])
    wake_targets = get_in(message, ["metadata", "wake_targets"])

    addressed? =
      cond do
        worker_pids == [] ->
          true

        wake_reason == "all_sessions" ->
          primary_pid = state.worker_participant_id
          primary_pid == nil or ConversationMessage.addressed_to?(primary_pid, message)

        is_list(wake_targets) ->
          Enum.any?(wake_targets, &(&1 in worker_pids))

        true ->
          Enum.any?(worker_pids, &ConversationMessage.addressed_to?(&1, message))
      end

    addressed? and
      not by_worker?(message, state) and not watch_message?(message) and
      not loop_router_note?(message, state) and
      get_in(message, ["metadata", "context_only"]) != true
  end

  defp loop_router_note?(message, %{loop_router_agent_id: router})
       when is_binary(router) and router != "" do
    message["agent_id"] == router and message_type(message) != "task_command" and
      is_nil(message["task_loop_request"])
  end

  defp loop_router_note?(_message, _state), do: false

  defp refresh_loop_router(
         %{delegator_agent_id: router, group_id: group_id, conversation_id: conversation_id} =
           state,
         %{"agent_id" => router}
       )
       when is_binary(router) and router != "" and is_binary(group_id) and
              is_binary(conversation_id) do
    loop_router =
      if SalixIM.TaskLoop.loop_runs?(%{
           "agent_group_id" => group_id,
           "conversation_id" => conversation_id
         }),
         do: router,
         else: nil

    %{state | loop_router_agent_id: loop_router}
  end

  defp refresh_loop_router(state, _message), do: state

  defp state_worker_pids(%{worker_participant_ids: [_ | _] = pids}), do: pids

  defp state_worker_pids(%{worker_participant_id: pid}) when is_binary(pid) and pid != "",
    do: [pid]

  defp state_worker_pids(_state), do: []

  defp watch_message?(message), do: message_type(message) in watch_types()

  defp watch_types,
    do: [
      TaskWorkerWatch.nudge_type(),
      TaskWorkerWatch.notify_type(),
      TaskWorkerWatch.status_type()
    ]

  defp message_type(message), do: get_in(message, ["metadata", "message_type"])

  # Whether a watch Message of `type` was written for the delegation `epoch`.
  defp sent?(messages, epoch, type),
    do: Enum.any?(messages, &(seq(&1) > epoch and message_type(&1) == type))

  # Whether the epoch's stop was told for good. A Task made from another
  # person's request was only told of a recoverable stall
  # (`SalixIM.TaskRequestTask`) while it stays active: a later stop of the same
  # epoch that is no stall still fails it.
  defp told?(%{self_review?: true}, messages, epoch),
    do:
      Enum.any?(
        messages,
        &(seq(&1) > epoch and message_type(&1) == TaskWorkerWatch.notify_type() and
            not SalixIM.TaskRequestTask.recoverable_stall?(
              get_in(&1, ["metadata", "task_worker_watch", "reason"]) || ""
            ))
      )

  defp told?(_state, messages, epoch), do: sent?(messages, epoch, TaskWorkerWatch.notify_type())

  # The delegation this actor waited for was answered: the wait is recorded,
  # and a reported stall is said to be over. One it did not wait for (a stale
  # one, a restarted actor's, an older delegation) is not measured. Salix's
  # notice that the sandbox failed or was lost tells the Task and ends the
  # wait, but it is no reply and no recovery.
  defp answered(state, _epoch, _at, %{"metadata" => %{"kind" => "sandbox_notice"}}),
    do: %{cancel(state) | pending: nil}

  defp answered(%{pending: %{epoch: epoch, stale: true}} = state, epoch, _at, _reply),
    do: %{state | pending: nil}

  defp answered(%{pending: %{epoch: epoch} = pending} = state, epoch, at, reply) do
    waited = max((timestamp_ms(reply["created_at"]) || now()) - at, 0)
    place = reply_place(state, reply)

    SystemsRuntime.Telemetry.execute(
      [:salix_im, :station_task, :answered],
      %{duration: waited},
      %{kind: place}
    )

    case Enum.reject(pending.reported, &(&1 == :running)) do
      [stage | _] ->
        Logger.info(
          "station Task delegation answered after a stall: stage=#{stage} place=#{place} epoch=#{epoch} age_ms=#{waited}",
          event: @recovered_event,
          component: "salix_im",
          group_id: state.group_id,
          conversation_id: state.conversation_id,
          worker_agent_id: state.worker_agent_id,
          stage: Atom.to_string(stage),
          place: Atom.to_string(place),
          vm_status: pending.vm_status,
          epoch_seq: epoch,
          age_ms: waited
        )

      [] ->
        :ok
    end

    %{cancel(state) | pending: nil, place: place}
  end

  defp answered(state, _epoch, _at, _reply), do: %{cancel(state) | pending: nil}

  # The station that posted the reply says where the Task runs; a reply
  # without one (none a station posts) keeps the place last reported.
  defp reply_place(state, reply),
    do:
      device_place(get_in(reply, ["metadata", "device_id"]), state) || state.pending.place ||
        state.place || :other

  defp ensure_pending(state, epoch, at, message_id, obligated_pids \\ nil)

  defp ensure_pending(
         %{pending: %{epoch: epoch, timer: timer}} = state,
         epoch,
         _at,
         _message_id,
         _obligated_pids
       )
       when is_reference(timer),
       do: state

  defp ensure_pending(
         %{pending: %{epoch: epoch, stale: true}} = state,
         epoch,
         _at,
         _message_id,
         _obligated_pids
       ),
       do: state

  defp ensure_pending(
         %{pending: %{epoch: epoch} = pending} = state,
         epoch,
         _at,
         message_id,
         obligated_pids
       ),
       do:
         arm(
           state,
           %{
             pending
             | message_id: Map.get(pending, :message_id) || message_id,
               obligated_pids: Map.get(pending, :obligated_pids) || obligated_pids
           },
           config()[:recheck_ms]
         )

  # A delegation found already older than `stale_ms` (an actor restarted long
  # after it) was reported by the actor that waited for it, if it stalled: it
  # is not reported again.
  defp ensure_pending(state, epoch, at, message_id, obligated_pids) do
    pending = %{
      epoch: epoch,
      message_id: message_id,
      obligated_pids: obligated_pids,
      at: at,
      reported: [],
      place: nil,
      vm_status: nil,
      timer: nil,
      token: nil,
      attempts: 0,
      stale: false
    }

    state = %{cancel(state) | pending: pending}
    age = max(now() - at, 0)

    if age >= config()[:stale_ms] do
      Logger.info(
        "station Task delegation older than stale_ms is not watched: epoch=#{epoch} age_ms=#{age}",
        event: @stale_event,
        component: "salix_im",
        group_id: state.group_id,
        conversation_id: state.conversation_id,
        worker_agent_id: state.worker_agent_id,
        epoch_seq: epoch,
        age_ms: age
      )

      %{state | pending: %{pending | stale: true}}
    else
      arm(state, pending, first_check_delay(at))
    end
  end

  # The first check is due at the earliest stage threshold after the
  # delegation, so one found late (actor restart, recovery) is not waited for
  # a whole threshold again.
  defp first_check_delay(at) do
    config = config()

    first =
      @thresholds
      |> Map.values()
      |> Enum.map(&Keyword.fetch!(config, &1))
      |> Enum.min()

    max(at + first - now(), 0)
  end

  defp arm(state, pending, delay) do
    token = Proc.make_ref()

    timer =
      SystemsClock.send_after(
        Proc.self(),
        {:station_task_timeout, pending.epoch, token},
        delay
      )

    %{state | pending: %{pending | timer: timer, token: token}}
  end

  defp recheck(state), do: arm(state, state.pending, config()[:recheck_ms])

  defp cancel(%{pending: %{timer: timer} = pending} = state) when is_reference(timer) do
    SystemsClock.cancel_timer(timer)
    %{state | pending: %{pending | timer: nil, token: nil}}
  end

  defp cancel(state), do: state

  # -- check -------------------------------------------------------------------

  # The timer fired: re-read the Task, and if its delegation is still the
  # one waited for and unanswered, read where the station stands.
  defp check(state) do
    waited = state.pending.epoch

    with {:ok, %{"kind" => "agent_task", "status" => "active"} = task} <-
           ConversationActor.get_conversation(state.owner),
         {:ok, messages} <- read_messages(state) do
      case decide_check(messages, state, task) do
        :quiet ->
          %{cancel(state) | pending: nil}

        {:unanswered, ^waited, at, message_id} ->
          pending = %{
            state.pending
            | message_id: Map.get(state.pending, :message_id) || message_id
          }

          assess(%{state | pending: pending}, at, messages)

        :none ->
          case beyond_window(state, messages) do
            %{pending: %{epoch: ^waited, timer: nil, at: at}} = state ->
              assess(state, at, messages)

            state ->
              state
          end

        decision ->
          settle_decision(state, decision)
      end
    else
      {:ok, _not_active} ->
        unwatch(state)

      {:error, :not_found} ->
        unwatch(state)

      {:error, reason} ->
        Logger.warning(
          "station task watch #{state.conversation_id}: Task not read, checked again: #{inspect(reason)}"
        )

        recheck(state)
    end
  end

  @doc false
  def decide_check(messages, state, task) do
    case decide(messages, state) do
      {:unanswered, epoch, _, _} = decision ->
        quiet =
          get_in(task, ["metadata", TaskWorkerWatch.quiet_key(), state.worker_participant_id])

        if is_integer(quiet) and quiet >= epoch and quiet_wakes_only?(messages, state) and
             not open_worker_obligation?(messages, state, quiet),
           do: :quiet,
           else: decision

      decision ->
        decision
    end
  end

  defp open_worker_obligation?(messages, state, quiet) do
    run_ended_seq = Map.get(state, :run_ended_seq)
    messages = TaskConversationInput.run_messages(messages, run_ended_seq)

    (Map.get(state, :worker_obligations) || %{})
    |> TaskConversationInput.run_obligations(run_ended_seq)
    |> active_worker_obligations(state_worker_pids(state))
    |> Enum.any?(fn {pid, %{"seq" => ob_seq}} ->
      is_integer(ob_seq) and ob_seq > 0 and
        case Enum.find(messages, &(seq(&1) == ob_seq)) do
          %{} = ob_msg -> not (TaskWorkerWatch.quiet_wake?(ob_msg) and ob_seq <= quiet)
          nil -> true
        end and
        not Enum.any?(messages, fn m ->
          m["participant_id"] == pid and reply_clears_obligation?(m, ob_seq, state)
        end)
    end)
  end

  # A quiet Loop run must never answer an outstanding human or Router request.
  defp quiet_wakes_only?(messages, state) do
    floor = settled_floor(messages, state)
    open = Enum.filter(messages, &(seq(&1) > floor and delegation?(&1, state)))
    open != [] and Enum.all?(open, &TaskWorkerWatch.quiet_wake?/1)
  end

  defp settled_floor(messages, state) do
    Enum.reduce(messages, Map.get(state, :run_ended_seq) || 0, fn m, acc ->
      if worker_reply?(m, state) or
           TaskWorkerWatch.stopped_for_worker?(m, state.worker_participant_id),
         do: max(seq(m), acc),
         else: acc
    end)
  end

  defp preset_run?(state, messages),
    do: state.preset_reflection? and quiet_wakes_only?(messages, state)

  defp quiet_preset(state, reason) do
    if reason != :idle_no_reply do
      Logger.warning(
        "station task watch #{state.conversation_id}: preset reflection skipped reason=#{reason}"
      )
    end

    case ConversationActor.preset_reflection_quiet(
           state.owner,
           state.worker_participant_id,
           state.pending.epoch
         ) do
      :ok -> %{cancel(state) | pending: nil}
      _ -> recheck(state)
    end
  end

  defp settle_decision(state, {:answered, epoch, at, reply}),
    do: answered(state, epoch, at, reply)

  defp settle_decision(state, {:unanswered, epoch, at, message_id}),
    do: ensure_pending(state, epoch, at, message_id)

  # A port that raises is a failure of this actor's (`guarded/2`): logged, and
  # the standing is asked for again.
  defp assess(%{pending: pending} = state, at, messages) do
    state = %{state | judged_tail: tail_seq(messages)}

    case TaskStations.standing(state.group_id, state.conversation_id) do
      :not_station ->
        left(state, messages, max(now() - at, 0))

      {:ok, standing} ->
        state = %{state | place: standing.place}
        {stage, session} = stage(state, standing, pending.epoch)
        act(state, stage, standing, session, messages, max(now() - at, 0))

      {:error, reason} ->
        Logger.warning(
          "station task watch #{state.conversation_id}: standing not read, checked again: #{inspect(reason)}"
        )

        recheck(state)
    end
  end

  # The stage, and the Session's status when the station was asked for it.
  defp stage(state, standing, epoch) do
    case given_stage(standing, epoch) do
      :given_no_reply ->
        case TaskStations.session_statuses(state.group_id, state.conversation_id) do
          {:ok, session} -> {session_stage(session), session}
          :unknown -> {:given_no_reply, nil}
        end

      stage ->
        {stage, nil}
    end
  end

  defp given_stage(%{place: place, vm_status: status}, _epoch)
       when place in [:cloud_vm, :sandbox] and status != "ready",
       do: :vm_not_ready

  defp given_stage(%{connected?: false}, _epoch), do: :station_offline

  defp given_stage(%{sent: sent}, epoch) when is_integer(sent) and sent < epoch, do: :not_given

  defp given_stage(_standing, _epoch), do: :given_no_reply

  defp session_stage(%{state: session_state}) when session_state in [:running, :waiting],
    do: :running

  # Idle with Messages pending: the station holds them and has not handed
  # them to its Session (turns held, or the Session not taken up since the
  # station started). A reminder would only add to them; waited out as a
  # station that cannot say.
  defp session_stage(%{state: :idle, pending: pending}) when is_integer(pending) and pending > 0,
    do: :given_no_reply

  defp session_stage(%{state: session_state}) when session_state in [:idle, :gone],
    do: :idle_no_reply

  defp session_stage(%{state: :cannot_start}), do: :cannot_start

  # The Group's Cloud VM has not come up: the wake asked for when the Task
  # was made or given the delegation did not bring it within the threshold.
  # The Router is told once, and the delegation checked on: the VM may still
  # come up, and its station answer. A coding sandbox that is not ready is
  # waited out below: its own `sandbox_notice` records what became of it and
  # ends this wait (`SalixWeb.CodingSandboxes`, `failed` and `lost`) without
  # waking the Router (Home reporting is handled in a follow-up).
  defp act(
         %{proactive_reflection?: true} = state,
         :vm_not_ready,
         %{place: :cloud_vm},
         _session,
         messages,
         age
       ) do
    if age >= threshold(:vm_not_ready) do
      settle_proactive_reflection(state, messages, "failed", "vm_not_ready")
    else
      recheck(state)
    end
  end

  defp act(state, :vm_not_ready, %{place: :cloud_vm} = standing, session, messages, age) do
    cond do
      sent?(messages, state.pending.epoch, TaskWorkerWatch.notify_type()) ->
        state |> report_once(:vm_not_ready, standing, session, age) |> recheck()

      age >= threshold(:vm_not_ready) and preset_run?(state, messages) ->
        quiet_preset(state, :vm_not_ready)

      age >= threshold(:vm_not_ready) ->
        tell(state, :vm_not_ready, "vm_not_ready", standing, session, age)

      true ->
        recheck(state)
    end
  end

  # A Task's own coding sandbox that billing refused to start for work through
  # this delegation, the Task told (`sandbox_notice`), is no infrastructure
  # stall. It is checked again, never reported; a later delegation the refusal
  # does not cover, or a sandbox that leaves the refusal and stalls, is.
  defp act(
         %{pending: %{epoch: epoch}} = state,
         :vm_not_ready,
         %{place: :sandbox, billing_refused_seq: seq},
         _session,
         _messages,
         _age
       )
       when is_integer(seq) and seq >= epoch,
       do: recheck(state)

  # A stage that is waited out, and a turn that runs: reported once past the
  # threshold, nothing written.
  defp act(state, stage, standing, session, _messages, age)
       when stage in @waiting_stages or stage == :running do
    state
    |> report_past_threshold(stage, standing, session, age)
    |> recheck()
  end

  # The Session sits idle without a reply (or the station has none of the
  # Task any more): reminded once the delegation and the idleness are both
  # old enough, then reported to the Router once idle that long again.
  defp act(
         %{proactive_reflection?: true} = state,
         :idle_no_reply,
         _standing,
         session,
         messages,
         age
       ) do
    threshold = threshold(:idle_no_reply)

    if age < threshold or not settled?(session, threshold) do
      recheck(state)
    else
      settle_proactive_reflection(state, messages, "completed", "idle_no_reply")
    end
  end

  defp act(state, :idle_no_reply, standing, session, messages, age) do
    epoch = state.pending.epoch
    threshold = threshold(:idle_no_reply)

    cond do
      told?(state, messages, epoch) ->
        state |> report_once(:idle_no_reply, standing, session, age) |> recheck()

      age < threshold or not settled?(session, threshold) ->
        recheck(state)

      preset_run?(state, messages) ->
        quiet_preset(state, :idle_no_reply)

      sent?(messages, epoch, TaskWorkerWatch.nudge_type()) ->
        tell(state, :idle_no_reply, "stopped_after_reminder", standing, session, age)

      true ->
        nudge(state, session, messages)
    end
  end

  # Its runtime does not start: no reminder (it would only add to what is
  # pending); the Router is told once the stage is old enough, or at once
  # when the failure reads as sign-in, quota or billing.
  defp act(
         %{proactive_reflection?: true} = state,
         :cannot_start,
         _standing,
         session,
         messages,
         age
       ) do
    if blocking_failure?(session.last_failure) or age >= threshold(:cannot_start) do
      settle_proactive_reflection(
        state,
        messages,
        "failed",
        session.last_failure || "cannot_start"
      )
    else
      recheck(state)
    end
  end

  defp act(state, :cannot_start, standing, session, messages, age) do
    cond do
      sent?(messages, state.pending.epoch, TaskWorkerWatch.notify_type()) ->
        state |> report_once(:cannot_start, standing, session, age) |> recheck()

      blocking_failure?(session.last_failure) or age >= threshold(:cannot_start) ->
        if preset_run?(state, messages),
          do: quiet_preset(state, :cannot_start),
          else: tell(state, :cannot_start, "cannot_start", standing, session, age)

      true ->
        recheck(state)
    end
  end

  defp settle_proactive_reflection(state, messages, target_status, reason) do
    if target_status == "failed" do
      Logger.warning(
        "station task watch #{state.conversation_id}: proactive reflection failed quietly (#{reason})"
      )
    end

    case ConversationActor.proactive_reflection_worker_stopped(
           state.owner,
           tail_seq(messages),
           target_status
         ) do
      {:ok, status} when status in ["completed", "failed", "cancelled", "archived"] ->
        unwatch(state)

      _other ->
        recheck(state)
    end
  end

  # In its state at least `threshold`, as the station measures it (a duration,
  # so the clocks need not agree); a station that does not say for how long
  # is taken at its word.
  defp settled?(%{for_ms: for_ms}, threshold) when is_integer(for_ms), do: for_ms >= threshold

  defp settled?(_session, _threshold), do: true

  defp blocking_failure?(text) when is_binary(text), do: Regex.match?(@blocking_failure, text)
  defp blocking_failure?(_text), do: false

  defp nudge(%{pending: pending} = state, session, messages) do
    epoch = pending.epoch

    quiet_only? =
      quiet_wakes_only?(messages, state) and
        case messages do
          [first | _] -> seq(first) <= settled_floor(messages, state) + 1
          [] -> false
        end

    result =
      TaskWorkerWatch.send_watch_message(
        state,
        state.worker_participant_id,
        "task-worker-watch:nudge:#{epoch}",
        TaskWorkerWatch.nudge_type(),
        TaskWorkerWatch.nudge_content(nil, quiet_wakes_only?: quiet_only?),
        %{"epoch_seq" => epoch, "issue" => nil, "station_state" => Atom.to_string(session.state)},
        reply_to_message_id: Map.get(pending, :message_id)
      )

    case result do
      :ok ->
        Logger.info(
          "station Task Worker reminded: its Session is #{session.state} without a reply: epoch=#{epoch}",
          event: @nudged_event,
          component: "salix_im",
          group_id: state.group_id,
          conversation_id: state.conversation_id,
          worker_agent_id: state.worker_agent_id,
          station_state: Atom.to_string(session.state),
          epoch_seq: epoch
        )

        recheck(%{state | pending: %{pending | attempts: 0}})

      :error ->
        retry_later(state)
    end
  end

  # No station takes part in the Task any more: the one that did answered
  # `gone` to what it was given (its Sessions of the Task ended) and left, or
  # none ever joined. Nothing will answer the delegation, so the Router is
  # told now, under the epoch's one notification key: one sent already (the Session was reported
  # idle before the station left, or this actor restarted after telling) is
  # not repeated. The stall is logged with the telling (or with nobody to
  # tell), under the place last known, and this wait ends: there is no
  # station to check on.
  defp left(%{pending: pending} = state, messages, age) do
    cond do
      preset_run?(state, messages) ->
        quiet_preset(state, :station_left)

      told?(state, messages, pending.epoch) ->
        %{state | pending: nil}

      true ->
        standing = %{place: state.place || :other, vm_status: nil}

        case notify(state, "station_left", nil) do
          :error -> retry_later(state)
          _told_or_nobody -> %{report(state, :station_left, standing, nil, age) | pending: nil}
        end
    end
  end

  # The Router is told, the stall reported with it, and the delegation is
  # checked on: it may still be answered.
  defp tell(%{pending: pending} = state, stage, reason, standing, session, age) do
    case notify(state, reason, session, standing[:vm_status]) do
      :ok ->
        %{state | pending: %{pending | attempts: 0}}
        |> report(stage, standing, session, age)
        |> recheck()

      :error ->
        retry_later(state)

      :none ->
        state |> report_once(stage, standing, session, age) |> recheck()
    end
  end

  # `:ok`, `:error` (the append failed, to be retried) or `:none` (no Router
  # participant to tell, logged: the stall is reported all the same). A child
  # Task that reports to its parent Task tells the parent Task's Worker first
  # (`SalixIM.ChildTaskReport`, keyed to the epoch); the notice to its silent
  # Router, delivered to nobody, then records in the Task that it was told.
  defp notify(state, reason, session, vm_status \\ nil)

  defp notify(%{report_to_parent?: true, pending: pending} = state, reason, session, vm_status) do
    with {:ok, conversation} <- ConversationActor.get_conversation(state.owner),
         result when result in [:ok, :unchanged] <-
           SalixIM.ChildTaskReport.notify_parent_stopped(conversation, reason, pending.epoch) do
      notify(%{state | report_to_parent?: false}, reason, session, vm_status)
    else
      _error -> :error
    end
  end

  # A Task made from another person's request fails only while its latest
  # Message is the one the stop was judged on (`judged_tail`): a newer
  # delegation or a Worker reply since leaves it active.
  defp notify(%{self_review?: true} = state, reason, session, vm_status) do
    with {:ok, conversation} <- ConversationActor.get_conversation(state.owner),
         told when told in [:ok, :unchanged] <-
           (case state.judged_tail do
              tail when is_integer(tail) ->
                SalixIM.TaskRequestTask.stopped(state.owner, conversation, reason, tail)

              _ ->
                :unchanged
            end) do
      notify(%{state | self_review?: false}, reason, session, vm_status)
    else
      _error -> :error
    end
  end

  defp notify(%{pending: pending} = state, reason, session, vm_status) do
    epoch = pending.epoch

    with delegator when is_binary(delegator) and delegator != "" <- state.delegator_agent_id,
         {:ok, router} <- ConversationActor.get_agent_participant(state.owner, delegator) do
      loop_state =
        state.group_id
        |> SalixIM.TaskLoop.get(state.conversation_id)
        |> loop_stop_state()

      TaskWorkerWatch.send_watch_message(
        state,
        router["participant_id"],
        "task-worker-watch:notify:#{epoch}",
        TaskWorkerWatch.notify_type(),
        notify_content(reason, session, vm_status, state.group_id, loop_state),
        %{
          "epoch_seq" => epoch,
          "issue" => if(reason == "cannot_start", do: reason),
          "reason" => reason,
          "station_state" => if(session, do: Atom.to_string(session.state)),
          "last_failure" => if(session, do: session.last_failure),
          "vm_status" => vm_status
        }
      )
    else
      other ->
        # Nobody to tell: the stall is at least logged and counted, once.
        Logger.warning(
          "station task watch #{state.conversation_id}: no Router participant to notify: #{inspect(other)}"
        )

        :none
    end
  end

  # Where the Group's VM is a retired Cloud VM (`SalixIM.Sandboxes.group_vm_retired?/1`)
  # Salix does not start it again, and `cloud_vm.start` is not offered: the
  # work moves to a sandbox Task. A Group VM on its Agent VMM Host is not
  # retired.
  defp notify_content("vm_not_ready", _session, vm_status, group_id, _loop_state) do
    if SalixIM.Sandboxes.group_vm_retired?(group_id),
      do:
        "The Worker for this Task runs on the Workspace's Cloud VM, and the Cloud VM is " <>
          "retired here (vm_not_ready, cloud_vm_retired): sandboxes have taken its place, and " <>
          "Salix does not start it again. Mark this Task failed with " <>
          "im_api.internal.update_conversation, then create a new Task with runs_on " <>
          "{kind: sandbox} for the work and tell the requester; files on the Cloud VM do not " <>
          "move with it. Do not wait_for this Task again.",
      else: cloud_vm_not_ready(vm_status)
  end

  defp notify_content(reason, session, _vm_status, _group_id, loop_state),
    do: notify_content(reason, session, loop_state)

  defp cloud_vm_not_ready(vm_status) do
    status =
      case vm_status do
        text when is_binary(text) and text != "" -> text
        _none -> "none"
      end

    "The Worker for this Task runs on the Workspace's Cloud VM, and the VM has not come up " <>
      "for it (vm_not_ready: its status is #{status}). Salix asked for the VM when the Task " <>
      "was given to it; it did not come up in time, and what the Task was given stays " <>
      "with it until the VM does. Call cloud_vm.start once to see what the VM does, and " <>
      "tell the requester what it answers; if it fails, mark the Task failed with " <>
      "im_api.internal.update_conversation or create a new Task at another place. " <>
      "The Task has not completed. Do not wait_for it again until the VM is up."
  end

  defp notify_content("cannot_start", session, _loop_state) do
    why =
      case session.last_failure do
        text when is_binary(text) and text != "" -> ": " <> String.slice(text, 0, 200)
        _none -> ""
      end

    "The Worker for this Task runs on a station, and that station cannot start a turn for it " <>
      "(cannot_start)#{why}. The station keeps trying, and what it was given stays pending there; " <>
      "if this reads as a sign-in, quota or billing problem, tell the requester to fix it on the " <>
      "station (or in Settings > Model & API for the Cloud VM) before the Task can continue. " <>
      "Do not wait_for it again until that changes. The Task has not completed; use " <>
      "im_api.internal.update_conversation to mark it failed, or send the Worker new " <>
      "instructions once the station runs again."
  end

  defp notify_content("station_left", _session, _loop_state) do
    "The Worker for this Task runs on a station, and that station no longer takes part in " <>
      "the Task (station_left): it has no Session of the Task any more, no result was " <>
      "published, and it is given nothing more here, so new instructions in this Task do " <>
      "not reach it. " <>
      "The Task has not completed. You are the Task creator and must decide: mark it failed " <>
      "or cancelled with im_api.internal.update_conversation, or create a new Task for the " <>
      "work that is left. Do not wait_for it again."
  end

  defp notify_content(reason, _session, loop_state),
    do: TaskWorkerWatch.notify_content(reason, %{}, loop_state: loop_state)

  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "active"}}), do: :active
  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "paused"}}), do: :paused
  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "pending"}}), do: :pending
  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "failed"}}), do: :failed
  defp loop_stop_state({:ok, _view}), do: nil
  defp loop_stop_state({:error, _reason}), do: :active

  # The stage is not done until its Message is durable. A failed append is
  # retried on a short timer, at most `@max_attempts` times; then checked
  # again as usual, the Message still due.
  defp retry_later(%{pending: pending} = state) do
    attempts = pending.attempts + 1

    if attempts > @max_attempts do
      Logger.warning(
        "station task watch #{state.conversation_id}: the watch Message for epoch #{pending.epoch} was not appended in #{pending.attempts} tries; checked again"
      )

      recheck(%{state | pending: %{pending | attempts: 0}})
    else
      pending = %{pending | attempts: attempts}
      arm(%{state | pending: pending}, pending, @retry_base_ms * attempts)
    end
  end

  # -- the Task's status after a Worker result ------------------------------------

  @doc false
  # `{result_seq, epoch, at_ms}` of the Worker's latest result above the
  # latest delegation (epoch 0 for none), unless the Router was told of it;
  # else `nil`.
  def pending_result(messages, state) when is_list(messages) do
    epoch =
      messages
      |> Enum.filter(&delegation?(&1, state))
      |> Enum.map(&seq/1)
      |> Enum.max(fn -> 0 end)

    # A self-reviewed Task's result before its sandbox stopped or turn failed is no result.
    interrupted =
      if Map.get(state, :self_review?) == true,
        do:
          messages
          |> Enum.filter(fn m ->
            terminal_interruption?(m, state) and not TaskRequestTask.stale_for_epoch?(m, epoch)
          end)
          |> Enum.map(&seq/1)
          |> Enum.max(fn -> 0 end),
        else: 0

    result =
      messages
      |> Enum.filter(fn m ->
        seq(m) > max(epoch, interrupted) and result?(m, state) and
          not (Map.get(state, :self_review?) == true and
                 TaskRequestTask.stale_for_epoch?(m, epoch))
      end)
      |> Enum.max_by(&seq/1, fn -> nil end)

    case result do
      nil ->
        nil

      result ->
        result_seq = seq(result)

        if status_sent?(messages, result_seq),
          do: nil,
          else: {result_seq, epoch, timestamp_ms(result["created_at"]) || now()}
    end
  end

  @runtime_notice_kinds ~w(sandbox_notice cloud_vm_notice)

  defp result?(message, state),
    do:
      worker_reply?(message, state) and not runtime_notice?(message) and
        not (Map.get(state, :self_review?) == true and
               TaskRequestTask.non_reply_notice?(message))

  defp runtime_notice?(message),
    do: get_in(message, ["metadata", "kind"]) in @runtime_notice_kinds

  defp sandbox_notice?(message), do: get_in(message, ["metadata", "kind"]) == "sandbox_notice"

  defp status_sent?(messages, result_seq),
    do:
      Enum.any?(
        messages,
        &(message_type(&1) == TaskWorkerWatch.status_type() and
            get_in(&1, ["metadata", "task_worker_watch", "result_seq"]) == result_seq)
      )

  defp review_from(state, messages) do
    messages = TaskConversationInput.run_messages(messages, Map.get(state, :run_ended_seq))

    case pending_result(messages, state) do
      {result_seq, _epoch, at} -> begin_review(state, result_seq, at)
      nil -> end_review(state)
    end
  end

  # A child Task that reports to its parent Task goes into review when its
  # sandbox's turn ends (`SalixIM.ConversationActor`, `coding_turn_ended`),
  # and its Router decides nothing.
  defp begin_review(%{report_to_parent?: true} = state, _result_seq, _at), do: end_review(state)

  defp begin_review(%{review: %{result_seq: result_seq}} = state, result_seq, _at), do: state

  @self_review_grace_ms 2_000

  defp begin_review(%{self_review?: true} = state, result_seq, at) do
    review = %{result_seq: result_seq, at: at, timer: nil, token: nil, attempts: 0}
    arm_review(%{end_review(state) | review: review}, self_review_grace_ms())
  end

  defp begin_review(state, result_seq, at) do
    review = %{result_seq: result_seq, at: at, timer: nil, token: nil, attempts: 0}
    arm_review(%{end_review(state) | review: review}, TaskWorkerWatch.grace_ms())
  end

  defp self_review_grace_ms, do: min(@self_review_grace_ms, TaskWorkerWatch.grace_ms())

  defp arm_self_review_backoff(%{review: review} = state) do
    attempts = Map.get(review, :attempts, 0)
    delay = min(pending_review_backoff_ms(attempts), config()[:recheck_ms])
    arm_review(%{state | review: %{review | attempts: attempts + 1}}, delay)
  end

  defp end_review(%{review: %{timer: timer}} = state) when is_reference(timer) do
    SystemsClock.cancel_timer(timer)
    %{state | review: nil}
  end

  defp end_review(state), do: %{state | review: nil}

  defp arm_review(%{review: review} = state, delay) do
    token = Proc.make_ref()

    timer =
      SystemsClock.send_after(
        Proc.self(),
        {:station_task_review, review.result_seq, token},
        delay
      )

    %{state | review: %{review | timer: timer, token: token}}
  end

  defp guarded_review(state, fun) do
    fun.()
  rescue
    error -> review_failed(state, Exception.message(error))
  catch
    kind, reason -> review_failed(state, Exception.format_banner(kind, reason))
  end

  defp review_failed(state, what) do
    Logger.warning(
      "station task watch #{state.conversation_id}: status check failed and runs again: #{what}"
    )

    case state.review do
      %{timer: nil} -> arm_review(state, config()[:recheck_ms])
      _ -> state
    end
  end

  # The grace after the result is over: the Router is told when the Task is
  # still active with this result its latest, the station's Session is done
  # with it and the Router's turn ended after it.
  defp review_check(%{review: review} = state) do
    with {:ok, %{"kind" => "agent_task", "status" => "active"} = conversation} <-
           ConversationActor.get_conversation(state.owner),
         true <- conversation["task_worker_agent_id"] == state.worker_agent_id,
         true <- TaskWorkerWatch.router_decides_status?(conversation),
         false <- SalixIM.TaskLoop.loop_runs?(conversation) do
      if state.self_review? and TaskRequestTask.tracked?(conversation) do
        review_check_tracked(state, conversation, review)
      else
        review_check_window(state, conversation, review)
      end
    else
      {:ok, %{"status" => status}} when status != "active" ->
        unwatch(state)

      {:error, :not_found} ->
        unwatch(state)

      {:error, reason} ->
        Logger.warning(
          "station task watch #{state.conversation_id}: status check not read, checked again: #{inspect(reason)}"
        )

        arm_review(state, config()[:recheck_ms])

      # Another result, a new delegation, a running Loop, or told already.
      _changed ->
        end_review(state)
    end
  end

  defp review_check_tracked(state, conversation, %{result_seq: expected_seq} = review) do
    case TaskRequestTask.active_interruption(conversation) do
      %{"reason" => reason, "seq" => iseq} ->
        _ = fail_task_on_interruption(state, reason, conversation["message_tail_seq"] || 0, iseq)
        end_review(state)

      nil ->
        case TaskRequestTask.active_pending_result(conversation) do
          {^expected_seq, _at} ->
            tail = conversation["message_tail_seq"] || 0

            case worker_settled(state, review) do
              :idle ->
                enter_review(state, tail)

              {:interrupted, outcome} ->
                fail_task_on_station_interrupted(state, outcome, tail, expected_seq)

              :running ->
                arm_self_review_backoff(state)
            end

          {other_seq, other_at} ->
            begin_review(state, other_seq, other_at || now())

          nil ->
            end_review(state)
        end
    end
  end

  defp review_check_window(state, conversation, review) do
    with {:ok, messages} <- read_messages(state),
         messages = TaskConversationInput.run_messages(messages, conversation["run_ended_seq"]),
         {result_seq, epoch, _at} when result_seq == review.result_seq <-
           pending_result(messages, state) do
      result_msg = Enum.find(messages, &(seq(&1) == result_seq))

      case worker_settled(state, review) do
        :running ->
          if state.self_review?,
            do: arm_self_review_backoff(state),
            else: arm_review(state, config()[:recheck_ms])

        {:interrupted, outcome} when state.self_review? ->
          fail_task_on_station_interrupted(state, outcome, tail_seq(messages), result_seq)

        :idle ->
          if state.self_review? do
            enter_review(state, tail_seq(messages))
          else
            case router_settled(state, review, result_msg) do
              {:ok, router_pid} -> tell_status(state, router_pid, epoch)
              :busy -> arm_review(state, TaskWorkerWatch.grace_ms())
            end
          end
      end
    else
      {:error, reason} ->
        Logger.warning(
          "station task watch #{state.conversation_id}: status check not read, checked again: #{inspect(reason)}"
        )

        arm_review(state, config()[:recheck_ms])

      _changed ->
        end_review(state)
    end
  end

  # A Task made from another person's request goes into review once the
  # station's Session is done with the result, as a Task whose Worker runs
  # inside Salix does (`SalixIM.ConversationActor.child_result_ready/3`,
  # fenced to the Messages read). A Message after them leaves the Task
  # active, and the result is checked again a grace later.
  defp enter_review(%{review: review} = state, tail_seq) do
    case ConversationActor.child_result_ready(state.owner, tail_seq, review.result_seq) do
      {:ok, "ready_for_review"} ->
        end_review(state)

      {:ok, _status} ->
        arm_review(state, TaskWorkerWatch.grace_ms())

      {:error, _reason} when review.attempts < @max_attempts ->
        review = %{review | attempts: review.attempts + 1}
        arm_review(%{state | review: review}, @retry_base_ms * review.attempts)

      {:error, reason} ->
        Logger.warning(
          "station task watch #{state.conversation_id}: giving up on review for result #{review.result_seq}: #{inspect(reason)}"
        )

        end_review(state)
    end
  end

  defp fail_task_on_station_interrupted(
         %{review: review} = state,
         outcome,
         tail_seq,
         expected_seq
       ) do
    case ConversationActor.task_request_station_interrupted(
           state.owner,
           tail_seq,
           expected_seq
         ) do
      {:ok, status} when status != "active" ->
        end_review(state)

      {:ok, "active"} ->
        arm_review(state, TaskWorkerWatch.grace_ms())

      {:error, _reason} when review.attempts < @max_attempts ->
        review = %{review | attempts: review.attempts + 1}
        arm_review(%{state | review: review}, @retry_base_ms * review.attempts)

      {:error, reason} ->
        Logger.warning(
          "station task watch #{state.conversation_id}: giving up on failing interrupted result #{review.result_seq} (#{outcome}): #{inspect(reason)}"
        )

        end_review(state)
    end
  end

  defp tail_seq(messages), do: messages |> Enum.map(&seq/1) |> Enum.max(fn -> 0 end)

  # For a self-reviewing `task_request` Task, `:idle` freezes `first_result_seq`
  # and publishes the reply directly to the requester, so only a confirmed `:idle`
  # with no pending messages and `:completed` (or omitted for older stations)
  # settles the Worker; `:failed`/`:aborted` fails the Task instead of publishing
  # intermediate progress; `:none`, `:unknown`, `:gone`, `:cannot_start`,
  # `:running`, `:waiting`, or pending messages keep checking.
  defp worker_settled(%{self_review?: true} = state, _review) do
    case TaskStations.session_statuses(state.group_id, state.conversation_id) do
      {:ok, %{state: :idle, pending: pending}} when is_integer(pending) and pending > 0 ->
        :running

      {:ok, %{state: :idle, last_turn_outcome: outcome}} when outcome in [:failed, :aborted] ->
        {:interrupted, outcome}

      {:ok, %{state: :idle, last_turn_outcome: :completed}} ->
        :idle

      {:ok, %{state: :idle, last_turn_outcome: _other}} ->
        :running

      {:ok, %{state: :idle}} ->
        :idle

      _not_confirmed_idle ->
        :running
    end
  end

  # `:idle` once ALL active station Sessions are not running and hold nothing
  # for the Worker; on single-session Tasks a station that cannot say counts as
  # idle once the result is old enough, whereas on multi-session Tasks `:unknown`
  # is NEVER treated as `:idle` so active secondaries are never cut short.
  defp worker_settled(state, review) do
    case TaskStations.session_statuses(state.group_id, state.conversation_id) do
      {:ok, %{state: session_state}} when session_state in [:running, :waiting] ->
        :running

      {:ok, %{state: session_state, pending: pending}}
      when session_state in [:idle, :cannot_start] and is_integer(pending) and pending > 0 ->
        :running

      {:ok, %{state: session_state}} when session_state in [:idle, :gone, :cannot_start] ->
        :idle

      _cannot_say ->
        if length(state_worker_pids(state)) > 1 do
          :running
        else
          if now() - review.at >= config()[:idle_no_reply_ms], do: :idle, else: :running
        end
    end
  end

  # -- multi-session coding async `ready_for_review` settlement ----------------
  # Bounded exponential backoff for `pending_review` polling (2s -> 4s -> 8s -> 16s -> 30s max).
  @pending_review_max_poll_ms 30_000

  defp sync_pending_review(state, %{
         "kind" => "agent_task",
         "runs_on" => %{"kind" => "sandbox"},
         "status" => "active",
         "metadata" => %{
           "pending_review" => %{
             "declared_seq" => declared_seq,
             "membership_revision" => membership_revision
           }
         }
       })
       when is_integer(declared_seq) and is_integer(membership_revision) do
    case state.pending_review do
      %{declared_seq: ^declared_seq, membership_revision: ^membership_revision, timer: timer}
      when is_reference(timer) ->
        state

      _ ->
        pr = %{
          declared_seq: declared_seq,
          membership_revision: membership_revision,
          attempts: 0,
          timer: nil,
          token: nil
        }

        arm_pending_review(%{end_pending_review(state) | pending_review: pr}, 0)
    end
  end

  defp sync_pending_review(state, _conversation), do: end_pending_review(state)

  defp end_pending_review(%{pending_review: %{timer: timer}} = state) when is_reference(timer) do
    SystemsClock.cancel_timer(timer)
    %{state | pending_review: nil}
  end

  defp end_pending_review(state), do: %{state | pending_review: nil}

  defp pending_review_backoff_ms(attempts) do
    base = config()[:pending_review_poll_ms]
    cap = max(base, @pending_review_max_poll_ms)
    min(base * Integer.pow(2, min(attempts, 4)), cap)
  end

  defp arm_pending_review_backoff(%{pending_review: pr} = state) do
    attempts = Map.get(pr, :attempts, 0)
    delay = pending_review_backoff_ms(attempts)
    arm_pending_review(%{state | pending_review: %{pr | attempts: attempts + 1}}, delay)
  end

  defp arm_pending_review(%{pending_review: pr} = state, delay) do
    token = Proc.make_ref()

    timer =
      SystemsClock.send_after(
        Proc.self(),
        {:station_task_pending_review, pr.declared_seq, pr.membership_revision, token},
        delay
      )

    %{state | pending_review: %{pr | timer: timer, token: token}}
  end

  defp guarded_pending_review(state, fun) do
    fun.()
  rescue
    error -> pending_review_failed(state, Exception.message(error))
  catch
    kind, reason -> pending_review_failed(state, Exception.format_banner(kind, reason))
  end

  defp pending_review_failed(state, what) do
    Logger.warning(
      "station task watch #{state.conversation_id}: pending_review check failed and runs again: #{what}"
    )

    case state.pending_review do
      %{timer: nil} -> arm_pending_review_backoff(state)
      _ -> state
    end
  end

  defp pending_review_check(%{pending_review: pr} = state) do
    with {:ok,
          %{
            "kind" => "agent_task",
            "runs_on" => %{"kind" => "sandbox"},
            "status" => "active",
            "metadata" =>
              %{
                "pending_review" => %{
                  "declared_seq" => declared_seq,
                  "membership_revision" => membership_revision
                }
              } = conv_meta
          } = conversation}
         when declared_seq == pr.declared_seq and membership_revision == pr.membership_revision <-
           ConversationActor.get_conversation(state.owner),
         {:ok, messages} <- read_messages(state) do
      run_ended_seq = conversation["run_ended_seq"]
      messages = TaskConversationInput.run_messages(messages, run_ended_seq)
      worker_pids = state_worker_pids(state)

      persisted_obligation =
        conv_meta["worker_obligations"]
        |> TaskConversationInput.run_obligations(run_ended_seq)
        |> active_worker_obligations(worker_pids)
        |> Enum.reduce(:none, fn {pid, %{"seq" => ob_seq}}, acc ->
          replied? =
            Enum.any?(messages, fn m ->
              m["participant_id"] == pid and reply_clears_obligation?(m, ob_seq, state)
            end)

          cond do
            replied? -> acc
            ob_seq > declared_seq -> :superseded
            acc == :none -> :still_open
            true -> acc
          end
        end)

      unanswered_obligation =
        Enum.reduce(messages, persisted_obligation, fn m, acc ->
          m_seq = seq(m)

          unanswered? =
            cond do
              watch_message?(m) or get_in(m, ["metadata", "context_only"]) == true ->
                false

              delegation?(m, state) ->
                not delegation_answered?(messages, m, state)

              # Sibling worker handoff (e.g. secondary posting `@lead ...`): check if
              # wake_targets hits any active worker that has not replied after m_seq.
              is_list(get_in(m, ["metadata", "wake_targets"])) ->
                targets =
                  get_in(m, ["metadata", "wake_targets"])
                  |> Enum.filter(&(&1 in worker_pids and &1 != m["participant_id"]))

                Enum.any?(targets, fn target_pid ->
                  not Enum.any?(messages, fn r ->
                    seq(r) > m_seq and r["participant_id"] == target_pid and
                      not SalixIM.ConversationMilestone.only_milestones?(r["content"])
                  end)
                end)

              true ->
                false
            end

          cond do
            not unanswered? -> acc
            m_seq > declared_seq -> :superseded
            acc == :none -> :still_open
            true -> acc
          end
        end)

      case unanswered_obligation do
        :superseded ->
          end_pending_review(state)

        :still_open ->
          arm_pending_review_backoff(state)

        :none ->
          case TaskStations.session_statuses(state.group_id, state.conversation_id) do
            {:ok, %{state: :idle, pending: 0}} ->
              observed_tail_seq = messages |> Enum.map(&seq/1) |> Enum.max(fn -> declared_seq end)

              case SalixIM.ConversationServer.coding_turn_ended_multi(
                     state.group_id,
                     state.conversation_id,
                     declared_seq,
                     observed_tail_seq,
                     membership_revision
                   ) do
                {:ok, "ready_for_review"} ->
                  end_pending_review(state)

                {:ok, _other} ->
                  arm_pending_review_backoff(state)

                {:error, _reason} ->
                  arm_pending_review_backoff(state)
              end

            _not_all_idle ->
              arm_pending_review_backoff(state)
          end
      end
    else
      {:ok, %{"status" => status}} when status != "active" ->
        unwatch(state)

      {:error, :not_found} ->
        unwatch(state)

      {:error, _reason} ->
        arm_pending_review_backoff(state)

      _cleared_or_superseded ->
        end_pending_review(state)
    end
  end

  # The Router's Session stopped no earlier than the result's second, so its
  # last turn had the result to act on: its participant id, or `:busy`.
  defp router_settled(state, review, result_msg) do
    with delegator when is_binary(delegator) and delegator != "" <- state.delegator_agent_id,
         {:ok, router} <- ConversationActor.get_agent_participant(state.owner, delegator),
         session_id when is_binary(session_id) and session_id != "" <-
           get_in(router, ["payload", "session_id"]),
         {:ok, %{"state" => "stopped"} = activity} <- SessionActivity.get(delegator, session_id) do
      router_pid = router["participant_id"]
      wake_targets = is_map(result_msg) && get_in(result_msg, ["metadata", "wake_targets"])
      router_woken? = not is_list(wake_targets) or router_pid in wake_targets

      if not router_woken? do
        # Peer-only @<slot> exchange settled without waking Router: notify Router now.
        {:ok, router_pid}
      else
        case timestamp_ms(activity["updated_at"]) do
          at when is_integer(at) and at >= div(review.at, 1_000) * 1_000 ->
            {:ok, router_pid}

          _ ->
            :busy
        end
      end
    else
      _ -> :busy
    end
  end

  defp tell_status(%{review: review} = state, router_pid, epoch) do
    result =
      TaskWorkerWatch.send_watch_message(
        state,
        router_pid,
        "task-worker-watch:status:#{review.result_seq}",
        TaskWorkerWatch.status_type(),
        TaskWorkerWatch.status_pending_content(),
        %{"epoch_seq" => epoch, "result_seq" => review.result_seq}
      )

    case result do
      :ok ->
        end_review(state)

      :error when review.attempts < @max_attempts ->
        review = %{review | attempts: review.attempts + 1}
        arm_review(%{state | review: review}, @retry_base_ms * review.attempts)

      :error ->
        Logger.warning(
          "station task watch #{state.conversation_id}: giving up on status notice for result #{review.result_seq}"
        )

        end_review(state)
    end
  end

  defp threshold(stage), do: Keyword.fetch!(config(), Map.fetch!(@thresholds, stage))

  defp report_past_threshold(state, stage, standing, session, age) do
    if age >= threshold(stage),
      do: report_once(state, stage, standing, session, age),
      else: state
  end

  defp report_once(%{pending: pending} = state, stage, standing, session, age) do
    if stage in pending.reported,
      do: state,
      else: report(state, stage, standing, session, age)
  end

  defp report(%{pending: pending} = state, stage, standing, session, age) do
    place = standing.place
    vm_status = standing[:vm_status]
    session_state = if session, do: Atom.to_string(session.state)

    facts = [
      event: if(stage == :running, do: @running_event, else: @stalled_event),
      component: "salix_im",
      group_id: state.group_id,
      conversation_id: state.conversation_id,
      worker_agent_id: state.worker_agent_id,
      stage: Atom.to_string(stage),
      place: Atom.to_string(place),
      vm_status: vm_status,
      station_state: session_state,
      pending_messages: if(session, do: session.pending),
      last_failure: if(session, do: session.last_failure),
      epoch_seq: pending.epoch,
      age_ms: age
    ]

    if stage == :running do
      Logger.info(
        "station Task delegation still being worked on: stage=running place=#{place} station_state=#{session_state} epoch=#{pending.epoch} age_ms=#{age}",
        facts
      )
    else
      Logger.warning(
        "station Task delegation unanswered: stage=#{stage} place=#{place} vm_status=#{vm_status || "-"} epoch=#{pending.epoch} age_ms=#{age}" <>
          if(session_state, do: " station_state=#{session_state}", else: ""),
        facts
      )

      SystemsRuntime.Telemetry.execute(
        [:salix_im, :station_task, :stalled],
        %{count: 1},
        %{phase: stage, kind: place}
      )
    end

    %{
      state
      | pending: %{
          pending
          | reported: [stage | pending.reported],
            place: place,
            vm_status: vm_status
        }
    }
  end

  defp timestamp_ms(value) when is_integer(value) and value > 10_000_000_000, do: value
  defp timestamp_ms(value) when is_integer(value) and value > 1_000_000_000, do: value * 1_000
  defp timestamp_ms(_value), do: nil

  defp now, do: SystemsClock.system_time(:millisecond)
end
