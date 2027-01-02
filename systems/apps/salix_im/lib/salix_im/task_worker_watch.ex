defmodule SalixIM.TaskWorkerWatch do
  @moduledoc """
  Tells a Task's Router when its Worker stopped without publishing a result,
  or when a Worker result left the Task `active` after the Router's turn.

  A plain single-Worker Task (`kind: agent_task`) has no
  supervisor: the Router delegates, calls `wait_for`, and is woken by the
  Worker's result Message. When the Worker instead stops without one — its
  model request failed and the session parked, its runtime is unavailable,
  or it simply ended a turn without replying — nothing wakes the Router. On
  staging over 14 days, 13 of 288 Worker sessions ended that way; each one
  was found only by the Router's `wait_for` timeout alarm, hundreds of
  which fire for nothing in between.

  This actor
  subscribes to the Worker session's activity, waits out a grace period
  after the session reports `stopped` or `error`, re-verifies, and then
  appends at most one reminder to the Worker and, if the Worker still does
  not publish, at most one notification to the Router per delegation. Both
  are ordinary system Messages in the Task, so the Router's notification is
  delivered like any Task input and ends its `wait_for`.

  The opposite gap is a Worker that did publish a result, after which the
  Router ended its turn without deciding the Task's status. Only the Router
  changes status, so such a Task stays `active` with nobody working on it
  (production, 2026-10-07: the Router forwarded the result and settled with
  `end_turn`). The Router's turn and the Task status live in different owners,
  so the check runs here, not in `end_turn`: once the Worker has stopped after
  its result and the Router's session has stopped after that result, a grace
  later, a still-active Task gets one `task_status_pending` notification to
  the Router per Worker result. A Loop Task whose Loop runs gets none: each
  of its results is one run, not the end of the work (`SalixIM.TaskLoop`).
  Once its Loop stopped or ended, its results are reviewed again. A
  station's Worker Session reports nothing here, so `SalixIM.StationTaskWatch`
  sends the same notification for a Task that runs on a station.

  ## Protocol assumptions (no formal model; see systems/AGENTS.md)

    * A "delegation" is the latest Message in the Task that the Worker was
      given (its delivery filter and mentions select the Worker), not
      authored by the Worker and not written by this actor (the Router's
      command, a user's follow-up). Its `seq` is the epoch every decision is
      keyed to. A Task that gave its Worker nothing, and whose Worker has
      published nothing, is left alone: a desktop meeting's entry goes to no
      participant, so its Worker owes nothing until the recording arrives.
    * The Worker "responded" when any Worker-authored Message other than
      one carrying only milestones has a `seq` above the epoch. A milestone
      shows the Worker at work; it answers no one. A responded Worker is
      never reminded or reported, whatever its session state: stopping
      after a reply is the normal end of a turn.
    * Per epoch: at most one reminder (`task_worker_nudge`), then at most
      one Router notification (`task_worker_stopped`). Both are appended
      with epoch-keyed idempotency keys, so a crash between the decision
      and the append cannot double-send, and a restarted actor recomputes
      the same decision from the Messages and the Task's
      `metadata.task_loop_quiet` (below). No state is kept outside the
      Conversation.
    * The reminder records the stop `version`; escalation normally requires a
      new version. For standard Router Tasks on a CMFT empty-shell Worker
      (`revision == 1`, `last_seq == 0`, no inputs), a persisted reminder ACK
      advances `source_seq` and sends `external_worker_unconfirmed_after_reminder`.
    * A stage completes only when its Message is durably appended. A failed
      append leaves the stage open and retries on a short timer, at most
      `@max_attempts` times per stop, after which the stop is given up and
      logged; a later stop starts afresh.
    * A blocking session issue (the runtime itself cannot run the Worker)
      skips the reminder and notifies the Router at once. A Worker whose
      model requests failed (`model_connection_failed`) is reminded first,
      since the model may answer again; if it stops again, the Router's
      notification names the model failure.
    * While a Loop Task's Loop runs, the Router's Messages other than the
      Task's command are not delegations: the command, the Loop's wakes and
      people's Messages give the Worker its work, and a Router note (such as
      a forwarded run result) asks for no reply. A failed Loop read counts as
      running.
    * A Loop's run wake that the Worker settled on purpose with
      `end_turn(outcome: "done", no_reply: true)`, in an activation that held
      only such wakes of this Task, owes no result: the Worker checked and had
      nothing to report. The Round reports it through the Loop's Task owner
      port (`SalixAgent.Loops.TaskOwner.quiet/4`), and the Task's owner
      records the settled wake's `seq` per Worker in the Task's
      `metadata.task_loop_quiet` (`SalixIM.ConversationActor`). It counts
      only while every delegation after the Worker's last result, and after
      the last `task_worker_stopped` for that Worker, is such a wake at or
      below that `seq`: a person's Message, the Router's command, a lifecycle
      notice of the Loop or a later wake still owes a result, and a failed
      write leaves the stop to the reminder as before. A delegation the
      Router was already told about does not block later quiet runs. The
      record is Conversation state, so a restarted actor decides the same; it
      is metadata, not a Message, so it is delivered to and shown to no one.
      The same quiet exit also settles a faultless (`issue == nil`)
      `task_worker_nudge` when every open delegation after the last settled
      floor (covered by the 200-message hot window with no open
      `worker_obligations`) is an unchanged Loop run wake, recording the
      original wake's `seq`.
    * A follow-up of the Task's Router (a Message the Router wrote itself,
      with no `message_type`) that the Worker settled the same way, after it
      published a result, owes no new result. The Round reports it through the same port
      and the Task's owner records it in the same per-Worker `seq`. The
      watch then reviews the Worker's latest result, as below, instead of
      reminding the Worker: the Router decides the status. A person's
      Message, a new command or another typed Message under the Router's name
      (such as `task_mail_followup`) still owes a result (owner decision, Yue Wu,
      2026-12-17: production showed 19 of 26 "ended without a result"
      reminders were such follow-ups).
    * Only `status == "active"` Tasks are watched; a Task the Router has
      already moved on from is left alone.
    * A Worker's child Task that reports to its parent Task
      (`report_to: "parent_task"`, `SalixIM.ChildTaskReport`) has a silent
      Router: a Worker result, once every Worker is idle, puts the Task in
      review itself (`SalixIM.ConversationActor.child_result_ready/2`, fenced
      by the Task's latest Message seq), and the Router notification goes to
      the parent Task's Worker instead, keyed to the epoch. A cross-Swarm
      ask's Task (`SalixIM.CrossSwarmAskTask`) goes into review the same way;
      a Worker that stops without a result for a reason other than a
      recoverable stall fails the ask instead of telling anyone.
    * A Worker result is the latest Worker-authored Message above the
      epoch. The status notification is keyed to its `seq`: at most one per
      result, idempotent across restarts. It waits for the Router session
      to report `stopped` at or after the result's `created_at`, so a Router
      that is still busy, or has not yet been delivered the result, is not
      woken a second time. A Router that stops with `error` is not notified.
      The Router session is subscribed only while such a result is pending,
      and is released once the notification is sent or given up.
    * Timer fences: stops are fenced by `version` (and `source_seq` for
      standard Router Tasks); `"recheck_liveness" => true` arms a recheck timer.
      Bounded timers: ≤ 1 `reconcile_retry`/Task + per Worker (≤ 6/Task) ≤ 1
      stop/evidence-retry, ≤ 1 `liveness_recheck`, ≤ 1 `observe_retry`.
  """

  alias SystemsRuntime.Proc

  use SystemsRuntime.Server

  alias SalixIM.Ports.{AgentDelivery, SessionActivity}
  alias SalixIM.{ConversationActor, ConversationMessage, Conversations, TaskRequestTask}
  alias SalixIM.{ConversationSource, ConversationSourceIdentity}

  require Logger

  @grace_ms :timer.minutes(1)
  @messages_window 50
  # The runtime cannot run
  # the Worker, so a reminder would only bounce.
  @billing_denial_issues ~w(insufficient_credits account_inactive missing_account)
  @blocking_failure_issues ~w(
    authentication_required
    subscription_authentication_required
    model_unavailable
    quota_exhausted
    provider_quota_exhausted
    rate_limited
    recovery_exhausted
    runtime_failed
  ) ++ @billing_denial_issues

  @nudge_type "task_worker_nudge"
  @notify_type "task_worker_stopped"
  @status_type "task_status_pending"
  @quiet_key "task_loop_quiet"
  @external_unconfirmed_reason "external_worker_unconfirmed_after_reminder"
  @external_recheck_ms 10 * 60_000 + 5_000
  @retry_backoff_ms [5_000, 15_000, 30_000, 60_000]
  @perm_obs_errs ~w(not_found session_activity_not_configured agent_not_found invalid_session_id)a
  @max_attempts 5
  @retry_base_ms 2_000

  defstruct owner: nil,
            capability: nil,
            group_id: nil,
            conversation_id: nil,
            # %{ {agent_id, session_id} => %{participant_id, agent_id, session_id, primary?, stop, attempts, card_activity} }
            workers: %{},
            worker_agent_id: nil,
            delegator_agent_id: nil,
            # The Router while the Task's Loop runs: its notes are no delegations.
            loop_router_agent_id: nil,
            # A Worker's child Task that reports to its parent Task
            # (`SalixIM.ChildTaskReport`): its silent Router is told nothing.
            report_to_parent?: false,
            task_request?: false,
            quick_cua?: false,
            run_started_at: nil,
            qq_card?: false,
            # The Router session, subscribed only while `review` is pending.
            router_ref: nil,
            router_participant_id: nil,
            # %{result_seq, result_at, epoch, phase, attempts, worker_ref} for the Worker
            # result whose Task status the Router has not decided yet.
            review: nil,
            # {timer_ref, token, attempts} when do_reconcile hits a transient owner read error.
            reconcile_retry: nil

  def start_link(opts), do: SystemsRuntime.Server.start_link(__MODULE__, opts)

  @doc "Re-read the Conversation and (re)attach to its Worker session."
  def reconcile(pid, capability, qq_card?),
    do: SystemsRuntime.Server.cast(pid, {:reconcile, Proc.self(), capability, qq_card?})

  @doc false
  def nudge_type, do: @nudge_type
  @doc false
  def notify_type, do: @notify_type
  @doc false
  def status_type, do: @status_type

  @doc false
  def quiet_key, do: @quiet_key

  @doc false
  # A Loop run wake the Worker may settle silently: the Task's
  # `task_loop_wake` Message, but not a lifecycle notice of its Loop
  # (`loop:<id>:lifecycle:...`, paused, exited or failed), which the Worker
  # reports in the Task (`SalixIM.TaskLoop`).
  def quiet_wake?(%{"actor_type" => "system", "source_message_id" => source} = message)
      when is_binary(source) do
    get_in(message, ["metadata", "message_type"]) == "task_loop_wake" and
      match?(["loop", _loop_id, _dedup], String.split(source, ":", parts: 3)) and
      not match?(["loop", _loop_id, "lifecycle:" <> _], String.split(source, ":", parts: 3))
  end

  def quiet_wake?(_message), do: false

  @doc false
  def stopped_for_worker?(message, worker),
    do:
      get_in(message, ["metadata", "message_type"]) == @notify_type and
        watch_for_worker?(message, worker)

  def pending_loop_wake?(record, messages, worker) do
    quiet = get_in(record, ["metadata", @quiet_key, worker]) || 0

    settled =
      Enum.reduce(messages, quiet, fn m, acc ->
        reply =
          m["participant_id"] == worker and
            not SalixIM.ConversationMilestone.only_milestones?(m["content"])

        stopped =
          stopped_for_worker?(m, worker)

        if reply or stopped, do: max(acc, m["seq"]), else: acc
      end)

    # Leave five minutes for delivery jitter before the next two-hour tick.
    cutoff = now() - 6_900_000

    Enum.any?(messages, fn m ->
      quiet_wake?(m) and m["seq"] > settled and (timestamp_ms(m["created_at"]) || 0) > cutoff
    end)
  end

  @doc false
  # A follow-up of the Task's Router `router_agent_id` the Worker may settle
  # silently once it has published a result: a Message the Router wrote
  # itself, which carries no `message_type`. Typed Messages under the
  # Router's name come from the runtime and may give the Worker new work
  # (`task_command`, `task_mail_followup`), so none of them counts.
  def router_follow_up?(%{"agent_id" => router} = message, router)
      when is_binary(router) and router != "" do
    message["actor_type"] == "agent" and
      get_in(message, ["metadata", "message_type"]) == nil
  end

  def router_follow_up?(_message, _router_agent_id), do: false

  @doc false
  def grace_ms do
    case SystemsRuntime.get_env(:salix_im, :task_worker_watch_grace_ms) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> @grace_ms
    end
  end

  @doc false
  def external_recheck_ms do
    ms = SystemsRuntime.get_env(:salix_im, :task_worker_watch_external_recheck_ms)
    if is_integer(ms) and ms > 0, do: ms, else: @external_recheck_ms
  end

  defp standard_router_task?(s),
    do:
      not (s.report_to_parent? or s.quick_cua? or s.task_request?) and
        text(s.delegator_agent_id) != ""

  defp standard_router_conv?(c),
    do:
      c["kind"] == "agent_task" and c["status"] == "active" and
        not (self_reviewing?(c) or match?(%{"collaboration" => %{}}, c["metadata"]) or
               Conversations.privacy_task?(c) or Conversations.quick_cua_task?(c) or
               Conversations.task_request_task?(c)) and text(c["created_by_agent_id"]) != ""

  defp retry_backoff_ms(n), do: Enum.at(@retry_backoff_ms, max(n - 1, 0), 60_000)
  defp perm_err?({:bad_request, _}), do: true
  defp perm_err?(r), do: r in @perm_obs_errs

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
        {:reconcile, owner, capability, qq_card?},
        %{owner: owner, capability: capability} = state
      ),
      do: {:noreply, do_reconcile(%{state | qq_card?: qq_card?})}

  def handle_cast({:reconcile, _caller, _capability, _qq_card?}, state), do: {:noreply, state}

  @impl true
  def handle_info({:session_activity_updated, agent_id, session_id}, state) do
    ref = {agent_id, session_id}

    cond do
      Map.has_key?(state.workers, ref) ->
        {:noreply, refresh_worker_activity(state, ref)}

      state.router_ref == ref ->
        {:noreply, refresh_router(state)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:task_status_pending_timeout, router_ref, version, token},
        %{router_ref: router_ref, review: %{phase: {:scheduled, version, _timer, token}}} = state
      ),
      do: {:noreply, handle_review_timeout(state, version)}

  def handle_info({:task_status_pending_timeout, _ref, _version, _token}, state),
    do: {:noreply, state}

  def handle_info({:task_worker_stopped_timeout, session_ref, version, token}, state) do
    case Map.get(state.workers, session_ref) do
      %{stop: {phase, ^version, _kind, _issue, _timer, ^token}}
      when phase in [:scheduled, :retry] or
             (is_tuple(phase) and elem(phase, 0) == :evidence_retry) ->
        {:noreply, handle_timeout(state, session_ref, version)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:task_worker_liveness_recheck, ref, tok}, s) do
    if match?(%{liveness_recheck: {_, ^tok}}, s.workers[ref]),
      do: {:noreply, refresh_worker_activity(reset_timer(s, ref, :liveness_recheck, nil), ref)},
      else: {:noreply, s}
  end

  def handle_info({:task_worker_observe_retry, ref, tok}, s) do
    if match?(%{observe_retry: {_, ^tok, _}}, s.workers[ref]),
      do: {:noreply, refresh_worker_activity(s, ref)},
      else: {:noreply, s}
  end

  def handle_info({:task_worker_reconcile_retry, tok}, %{reconcile_retry: {_, tok, _}} = s),
    do: {:noreply, do_reconcile(s)}

  def handle_info(_message, state), do: {:noreply, state}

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
        if standard_router_task?(state) or not is_nil(state.reconcile_retry),
          do: retry_reconcile(state),
          else: state
    end
  end

  defp watch(state, conversation) do
    with worker_agent_id when is_binary(worker_agent_id) and worker_agent_id != "" <-
           conversation["task_worker_agent_id"],
         {:roster, {:ok, %{"workers" => roster_workers}}} <-
           {:roster, ConversationActor.task_worker_identities(state.owner)} do
      salix_workers =
        roster_workers
        |> Enum.filter(fn w ->
          SalixIM.ConversationSource.receives_messages?(w) and
            is_binary(get_in(w, ["payload", "session_id"])) and
            get_in(w, ["payload", "session_id"]) != ""
        end)

      if salix_workers == [] do
        unwatch(state)
      else
        desired_refs =
          Map.new(salix_workers, fn w ->
            sid = get_in(w, ["payload", "session_id"])
            ref = {w["agent_id"], sid}

            {ref,
             %{
               participant_id: w["participant_id"],
               agent_id: w["agent_id"],
               session_id: sid,
               primary?: w["primary"] == true
             }}
          end)

        report_to_parent? = self_reviewing?(conversation)
        cancel_t(state.reconcile_retry)

        state =
          %{
            state
            | worker_agent_id: worker_agent_id,
              reconcile_retry: nil,
              report_to_parent?: report_to_parent?,
              task_request?: Conversations.task_request_task?(conversation),
              quick_cua?: Conversations.quick_cua_task?(conversation),
              run_started_at: conversation["run_started_at"],
              # A Collaborative Task's Router, the silent Router of a child
              # Task that reports to its parent Task, and the Router of a
              # privacy chat's Task are told nothing.
              delegator_agent_id:
                if(
                  match?(%{"collaboration" => %{}}, conversation["metadata"]) or
                    SalixIM.Conversations.privacy_task?(conversation) or
                    report_to_parent?,
                  do: nil,
                  else: conversation["created_by_agent_id"]
                )
          }
          |> sync_workers(desired_refs)

        Enum.reduce(
          Map.keys(state.workers),
          state,
          &refresh_worker_activity(&2, &1, conversation)
        )
      end
    else
      {:roster, {:error, r}} when r != :not_found ->
        if standard_router_task?(state) or standard_router_conv?(conversation),
          do: retry_reconcile(state),
          else: unwatch(state)

      _ ->
        unwatch(state)
    end
  end

  defp sync_workers(state, desired_refs) do
    removed = Map.keys(state.workers) -- Map.keys(desired_refs)

    state =
      Enum.reduce(removed, state, fn {agent_id, session_id} = ref, acc ->
        worker = Map.fetch!(acc.workers, ref)
        cancel_worker_timers(worker)
        _ = SessionActivity.unsubscribe(agent_id, session_id)
        %{acc | workers: Map.delete(acc.workers, ref)}
      end)

    Enum.reduce(desired_refs, state, fn {ref, info}, acc ->
      case Map.get(acc.workers, ref) do
        %{} = existing ->
          {agent_id, session_id} = ref

          subscribed? =
            if Map.get(existing, :subscribed?, true) do
              true
            else
              case SessionActivity.subscribe(agent_id, session_id) do
                :ok -> true
                {:error, _reason} -> false
              end
            end

          updated =
            existing
            |> Map.merge(info)
            |> Map.put(:subscribed?, subscribed?)

          %{acc | workers: Map.put(acc.workers, ref, updated)}

        nil ->
          {agent_id, session_id} = ref

          case SessionActivity.subscribe(agent_id, session_id) do
            :ok ->
              entry =
                Map.merge(info, %{
                  stop: nil,
                  stop_epoch: nil,
                  attempts: 0,
                  card_activity: nil,
                  subscribed?: true
                })

              %{acc | workers: Map.put(acc.workers, ref, entry)}

            {:error, reason} ->
              Logger.warning(
                "task worker watch #{acc.conversation_id}: subscribe failed: #{inspect(reason)}"
              )

              # Keep the worker tracked even when PubSub subscribe fails so
              # workers_idle_status/1 never misses an active secondary session.
              entry =
                Map.merge(info, %{
                  stop: nil,
                  stop_epoch: nil,
                  attempts: 0,
                  card_activity: nil,
                  subscribed?: false
                })

              %{acc | workers: Map.put(acc.workers, ref, entry)}
          end
      end
    end)
  end

  defp unwatch(%{workers: workers} = state) do
    Enum.each(workers, fn {{agent_id, session_id}, worker} ->
      cancel_worker_timers(worker)
      _ = SessionActivity.unsubscribe(agent_id, session_id)
    end)

    cancel_t(state.reconcile_retry)

    %{
      end_review(state)
      | workers: %{},
        reconcile_retry: nil,
        run_started_at: nil,
        task_request?: false,
        quick_cua?: false
    }
  end

  # -- activity ----------------------------------------------------------------

  defp refresh_worker_activity(state, {agent_id, session_id} = ref, conversation \\ nil) do
    if Map.has_key?(state.workers, ref) do
      case SessionActivity.get(agent_id, session_id) do
        {:ok, activity} when is_map(activity) ->
          state |> reset_timer(ref, :observe_retry, nil) |> observe(ref, activity, conversation)

        {:error, reason} ->
          if standard_router_task?(state) and not perm_err?(reason) do
            w = state.workers[ref]
            val = arm_backoff(w[:observe_retry], &{:task_worker_observe_retry, ref, &1})
            put_worker(state, ref, Map.put(w, :observe_retry, val))
          else
            reset_timer(state, ref, :observe_retry, nil)
          end

        _ ->
          state
      end
    else
      state
    end
  end

  defp observe(state, ref, activity, conversation) do
    recheck =
      if standard_router_task?(state) and activity["recheck_liveness"] == true do
        tok = Proc.make_ref()
        {arm_after({:task_worker_liveness_recheck, ref, tok}, external_recheck_ms()), tok}
      end

    state =
      state |> notify_qq_activity(ref, activity) |> reset_timer(ref, :liveness_recheck, recheck)

    worker = Map.fetch!(state.workers, ref)
    source_seq = worker_source_seq(state, activity, worker)

    case monitored(activity) do
      {:ok, kind, version, issue} ->
        case {worker.stop, Map.get(worker, :stop_source_seq)} do
          {{_phase, ^version, _kind, _issue, _timer, _token}, ^source_seq} ->
            state

          _ ->
            case resolve_observed_epoch(state, conversation) do
              {:ok, observed_epoch, immediate_result?} ->
                schedule(
                  state,
                  ref,
                  kind,
                  version,
                  source_seq,
                  issue,
                  activity,
                  observed_epoch,
                  immediate_result? and kind == :stopped
                )

              :unwatch ->
                unwatch(state)

              :transient_error ->
                state
            end
        end

      :not_monitored ->
        # A Worker runs again: cancel its stop timer and any pending review.
        cancel_worker_stop(worker)

        worker =
          %{worker | stop: nil, stop_epoch: nil, attempts: 0} |> Map.put(:stop_source_seq, nil)

        %{end_review(state) | workers: Map.put(state.workers, ref, worker)}
    end
  end

  defp resolve_observed_epoch(%{task_request?: false, quick_cua?: false}, _conversation),
    do: {:ok, nil, false}

  defp resolve_observed_epoch(state, conversation) do
    conv_result =
      if is_map(conversation),
        do: {:ok, conversation},
        else: ConversationActor.get_conversation(state.owner)

    case conv_result do
      {:ok, %{"kind" => "agent_task", "status" => "active"} = conv} ->
        observed_epoch =
          cond do
            state.quick_cua? -> get_in(conv, ["metadata", "voice_turn_epoch"]) || 0
            TaskRequestTask.tracked?(conv) -> TaskRequestTask.active_pending_epoch(conv) || 0
            (conv["message_tail_seq"] || 0) == 0 -> 0
            true -> nil
          end

        immediate_result? =
          state.task_request? and TaskRequestTask.tracked?(conv) and
            TaskRequestTask.active_pending_result(conv) != nil and
            TaskRequestTask.active_interruption(conv) == nil

        {:ok, observed_epoch, immediate_result?}

      {:ok, _not_active} ->
        :unwatch

      {:error, :not_found} ->
        :unwatch

      {:error, _transient} ->
        :transient_error
    end
  end

  # Reuse this subscription. No extra timer, per-tool notification or Group scan.
  # A missing card is retried when its initial publication reconciles the watch.
  defp notify_qq_activity(%{qq_card?: true} = state, ref, %{"state" => kind} = activity)
       when kind in ~w(active error) do
    worker = Map.fetch!(state.workers, ref)
    fingerprint = {ref, kind, activity["issue"]}

    if worker.card_activity == fingerprint do
      state
    else
      case ConversationActor.notify_qq_task_activity(state.owner, ref, activity) do
        {:ok, _} ->
          %{state | workers: Map.put(state.workers, ref, %{worker | card_activity: fingerprint})}

        _ ->
          state
      end
    end
  end

  defp notify_qq_activity(state, ref, %{"state" => "stopped"}) do
    worker = Map.fetch!(state.workers, ref)
    %{state | workers: Map.put(state.workers, ref, %{worker | card_activity: nil})}
  end

  defp notify_qq_activity(state, _ref, _activity), do: state

  # Consumer half of the activity version fence: timestamps may collide, so
  # only the writer-owned opaque revision identifies one stop.
  defp monitored(%{"state" => "stopped", "version" => version})
       when is_binary(version) and version != "",
       do: {:ok, :stopped, version, nil}

  defp monitored(%{"state" => "error", "version" => version} = activity)
       when is_binary(version) and version != "",
       do: {:ok, :error, version, text(activity["issue"])}

  defp monitored(_activity), do: :not_monitored

  defp schedule(
         state,
         ref,
         kind,
         version,
         source_seq,
         issue,
         activity,
         observed_epoch,
         immediate_result?
       ) do
    worker = Map.fetch!(state.workers, ref)
    cancel_worker_stop(worker)
    token = Proc.make_ref()

    delay = stop_grace(state, worker, source_seq, activity, immediate_result?)

    timer =
      SystemsClock.send_after(
        Proc.self(),
        {:task_worker_stopped_timeout, ref, version, token},
        delay
      )

    worker = %{
      worker
      | stop: {:scheduled, version, kind, issue, timer, token},
        stop_epoch: observed_epoch,
        attempts: 0
    }

    put_worker(state, ref, Map.put(worker, :stop_source_seq, source_seq))
  end

  defp stop_grace(%{quick_cua?: true}, _w, _seq, _act, _immediate?), do: 0
  defp stop_grace(%{task_request?: true}, _w, _seq, _act, true), do: 0

  defp stop_grace(s, w, seq, act, _immediate?) do
    if standard_router_task?(s) and is_integer(seq) and w[:last_source_seq] not in [nil, seq],
      do: grace_ms(),
      else: remaining_grace(act, s.run_started_at)
  end

  defp put_worker(state, ref, w), do: %{state | workers: Map.put(state.workers, ref, w)}
  defp arm_after(msg, ms), do: SystemsClock.send_after(Proc.self(), msg, ms)

  defp worker_source_seq(%{conversation_id: cid} = s, act, w) do
    case standard_router_task?(s) && get_in(act, ["_conversation_sources", w.participant_id]) do
      %{"conversation_id" => ^cid, "seq" => n} when is_integer(n) -> n
      _ -> nil
    end
  end

  defp retry_reconcile(s) do
    %{s | reconcile_retry: arm_backoff(s.reconcile_retry, &{:task_worker_reconcile_retry, &1})}
  end

  defp arm_backoff(prev, msg_fn) do
    cancel_t(prev)
    {n, tok} = {if(match?({_, _, _}, prev), do: elem(prev, 2) + 1, else: 1), Proc.make_ref()}
    {arm_after(msg_fn.(tok), retry_backoff_ms(n)), tok, n}
  end

  defp reset_timer(state, ref, key, val) do
    w = state.workers[ref]
    cancel_t(w[key])
    put_worker(state, ref, Map.put(w, key, val))
  end

  defp cancel_t(t) when is_tuple(t), do: SystemsClock.cancel_timer(elem(t, 0))
  defp cancel_t(_), do: :ok

  defp cancel_worker_timers(w) do
    cancel_worker_stop(w)
    cancel_t(w[:liveness_recheck])
    cancel_t(w[:observe_retry])
  end

  # The grace runs from the stop the runtime reported, so a stop found late
  # (actor restart, recovery) does not wait a full grace again.
  defp remaining_grace(activity, run_started_at \\ nil) do
    grace = grace_ms()

    case SalixIM.TaskConversationInput.clamp_wait_start(
           timestamp_ms(activity["updated_at"]),
           run_started_at
         ) do
      nil -> grace
      at -> (at + grace - now()) |> max(0) |> min(grace)
    end
  end

  defp timestamp_ms(value) when is_integer(value) and value > 10_000_000_000, do: value
  defp timestamp_ms(value) when is_integer(value) and value > 1_000_000_000, do: value * 1_000
  defp timestamp_ms(_value), do: nil

  defp cancel_worker_stop(%{stop: {_phase, _version, _kind, _issue, timer, _token}})
       when is_reference(timer) do
    SystemsClock.cancel_timer(timer)
    :ok
  end

  defp cancel_worker_stop(_worker), do: :ok

  # -- decision ----------------------------------------------------------------

  defp handle_timeout(state, ref, version) do
    worker = Map.fetch!(state.workers, ref)
    {phase, ^version, kind, issue, _timer, _token} = worker.stop
    evidence_attempts = if match?({:evidence_retry, _}, phase), do: elem(phase, 1), else: 0
    spec = {version, kind, issue}
    source_seq = worker[:stop_source_seq]
    observed_epoch = Map.get(worker, :stop_epoch)
    {agent_id, session_id} = ref

    with {:conv, {:ok, %{"kind" => "agent_task", "status" => "active"} = conversation}} <-
           {:conv, ConversationActor.get_conversation(state.owner)},
         true <- conversation["task_worker_agent_id"] == state.worker_agent_id,
         {:activity, {:ok, activity}} <- {:activity, SessionActivity.get(agent_id, session_id)},
         {:ok, ^kind, ^version, ^issue} <- monitored(activity),
         ^source_seq <- worker_source_seq(state, activity, worker),
         {:messages, {:ok, messages}} <-
           {:messages, read_timeout_messages(state, conversation["run_ended_seq"])} do
      loop_result = SalixIM.TaskLoop.get(state.group_id, state.conversation_id)
      loop_runs? = loop_running_active?(loop_result)

      state = retry_unsubscribed_workers(state)
      worker = Map.fetch!(state.workers, ref)

      ids = %{
        worker_participant_id: worker.participant_id,
        worker_agent_id: worker.agent_id,
        primary?: worker.primary?,
        loop_router_agent_id: if(loop_runs?, do: state.delegator_agent_id),
        router_agent_id: state.delegator_agent_id,
        quiet_seq: get_in(conversation, ["metadata", @quiet_key, worker.participant_id]),
        task_request?: state.task_request?,
        quick_cua?: state.quick_cua?
      }

      {effective_kind, effective_issue} =
        if kind == :error and issue == "subscription_authentication_required" and
             SessionActivity.subscription_auth_recovered?(agent_id, activity) do
          {:stopped, nil}
        else
          {kind, issue}
        end

      conv_tail = conversation["message_tail_seq"]
      msg_tail = tail_of(messages)

      if (Conversations.task_request_task?(conversation) or
            Conversations.quick_cua_task?(conversation) or
            Conversations.proactive_reflection_task?(conversation)) and is_integer(conv_tail) and
           msg_tail > conv_tail do
        retry_later(state, ref, version, kind, issue)
      else
        conv_tail = conv_tail || 0

        case decide_for_timeout(
               state,
               conversation,
               messages,
               ids,
               worker,
               activity,
               effective_kind,
               effective_issue,
               version,
               observed_epoch,
               conv_tail,
               msg_tail
             ) do
          :retry ->
            retry_later(state, ref, version, kind, issue)

          :evidence_retry ->
            arm_stop(state, ref, spec, {:evidence_retry, evidence_attempts + 1})

          {:wait_grace, wait_ms} ->
            arm_stop(state, ref, spec, {:scheduled, wait_ms})

          :stale ->
            clear_stop_and_reconcile(state, ref)

          {{:review, epoch, result_seq, result_at}, fence_tail} ->
            if router_decides_status?(conversation) and not loop_runs? do
              case workers_idle_status(state) do
                :idle when state.report_to_parent? ->
                  case child_result_ready(state, fence_tail, result_seq) do
                    :ok ->
                      worker = %{
                        worker
                        | stop: {:acted, version, kind, issue, nil, nil},
                          attempts: 0
                      }

                      %{state | workers: Map.put(state.workers, ref, worker)}

                    :error ->
                      retry_later(state, ref, version, kind, issue)
                  end

                :idle ->
                  worker = %{
                    worker
                    | stop: {:acted, version, kind, issue, nil, nil},
                      attempts: 0
                  }

                  state = %{state | workers: Map.put(state.workers, ref, worker)}
                  begin_review(state, ref, epoch, result_seq, result_at)

                :error ->
                  retry_later(state, ref, version, kind, issue)

                :busy ->
                  if any_unsubscribed_worker?(state) do
                    retry_later(state, ref, version, kind, issue)
                  else
                    worker = %{
                      worker
                      | stop: {:acted, version, kind, issue, nil, nil},
                        attempts: 0
                    }

                    %{state | workers: Map.put(state.workers, ref, worker)}
                  end
              end
            else
              worker = %{
                worker
                | stop: {:acted, version, kind, issue, nil, nil},
                  attempts: 0
              }

              %{state | workers: Map.put(state.workers, ref, worker)}
            end

          {decision, fence_tail} ->
            # A silent Router's Task is judged on the snapshot that made the decision.
            decision =
              case decision do
                {:notify, epoch, reason} when state.report_to_parent? ->
                  {:notify, epoch, reason, fence_tail, nil}

                decision ->
                  decision
              end

            nudge_opts =
              if match?({:nudge, _, _}, decision),
                do: [
                  quiet_wakes_only?:
                    quiet_wakes_only?(
                      messages,
                      Map.put(ids, :run_ended_seq, conversation["run_ended_seq"])
                    )
                ],
                else: []

            case act(
                   state,
                   ref,
                   worker,
                   decision,
                   version,
                   effective_issue,
                   activity,
                   loop_result,
                   nudge_opts
                 ) do
              :stale ->
                clear_stop_and_reconcile(state, ref)

              :evidence_retry ->
                arm_stop(state, ref, spec, {:evidence_retry, evidence_attempts + 1})

              :error ->
                retry_later(state, ref, version, kind, issue)

              done ->
                if done == :ok, do: count_interruption(decision, messages, worker)
                worker = Map.put(worker, :last_source_seq, source_seq)

                # If a secondary worker just finished and all workers are now idle,
                # check whether the primary worker had a deferred reviewable result.
                if not worker.primary? and is_nil(state.review) and
                     router_decides_status?(conversation) and not loop_runs? do
                  case workers_idle_status(state) do
                    :idle ->
                      worker = %{
                        worker
                        | stop: {:acted, version, kind, issue, nil, nil},
                          attempts: 0
                      }

                      acted = %{state | workers: Map.put(state.workers, ref, worker)}

                      case maybe_begin_deferred_primary_review(acted, conversation, messages) do
                        {:ok, state} -> state
                        # The child Task did not go into review: this stop is checked again.
                        :error -> retry_later(state, ref, version, kind, issue)
                      end

                    :error ->
                      retry_later(state, ref, version, kind, issue)

                    :busy ->
                      if any_unsubscribed_worker?(state) do
                        retry_later(state, ref, version, kind, issue)
                      else
                        worker = %{
                          worker
                          | stop: {:acted, version, kind, issue, nil, nil},
                            attempts: 0
                        }

                        %{state | workers: Map.put(state.workers, ref, worker)}
                      end
                  end
                else
                  worker = %{
                    worker
                    | stop: {:acted, version, kind, issue, nil, nil},
                      attempts: 0
                  }

                  %{state | workers: Map.put(state.workers, ref, worker)}
                end
            end
        end
      end
    else
      {:conv, r} when r == {:error, :not_found} or elem(r, 0) == :ok ->
        unwatch(state)

      {t, {:error, r}} when t in [:conv, :messages, :activity] ->
        if standard_router_task?(state) and (t != :activity or not perm_err?(r)),
          do: arm_stop(state, ref, spec, {:evidence_retry, evidence_attempts + 1}),
          else: clear_stop_and_reconcile(state, ref)

      _changed ->
        clear_stop_and_reconcile(state, ref)
    end
  end

  defp arm_stop(s, ref, {ver, kind, issue}, mode) do
    {w, tok, arg, cid} = {s.workers[ref], Proc.make_ref(), elem(mode, 1), s.conversation_id}
    cancel_worker_stop(w)
    {p, ms} = if elem(mode, 0) == :scheduled, do: mode, else: {mode, retry_backoff_ms(arg)}
    if mode == {:evidence_retry, @max_attempts}, do: Logger.warning("watch #{cid}: retries")
    t = arm_after({:task_worker_stopped_timeout, ref, ver, tok}, ms)
    put_worker(s, ref, %{w | stop: {p, ver, kind, issue, t, tok}, attempts: 0})
  end

  defp clear_stop_and_reconcile(state, ref) do
    w = state.workers[ref]
    cancel_worker_stop(w)
    w = %{w | stop: nil, stop_epoch: nil, attempts: 0}
    put_worker(state, ref, Map.put(w, :stop_source_seq, nil)) |> do_reconcile()
  end

  defp decide_for_timeout(
         state,
         conversation,
         messages,
         ids,
         worker,
         activity,
         effective_kind,
         effective_issue,
         version,
         observed_epoch,
         conv_tail,
         msg_tail
       ) do
    qcc_epoch = get_in(conversation, ["metadata", "voice_turn_epoch"])

    cond do
      ids.quick_cua? and is_integer(qcc_epoch) and observed_epoch != qcc_epoch ->
        {:none, conv_tail}

      ids.quick_cua? and is_integer(qcc_epoch) ->
        case worker_consumed_status(state, worker, activity, qcc_epoch) do
          :consumed ->
            decision =
              decide(
                messages,
                Map.put(ids, :qcc_epoch, qcc_epoch),
                effective_kind,
                effective_issue,
                version
              )

            {decision, msg_tail}

          :not_consumed ->
            {:none, conv_tail}

          _ ->
            :retry
        end

      Conversations.task_request_task?(conversation) and TaskRequestTask.tracked?(conversation) ->
        epoch = TaskRequestTask.active_pending_epoch(conversation) || 0

        case {TaskRequestTask.active_pending_result(conversation),
              TaskRequestTask.active_interruption(conversation)} do
          {{result_seq, result_at}, _} ->
            {{:review, epoch, result_seq, result_at || now()}, conv_tail}

          {nil, %{"reason" => reason, "seq" => iseq}} ->
            {{:notify, epoch, reason, conv_tail, iseq}, conv_tail}

          {nil, nil} ->
            decide_tracked_external_stop(
              state,
              messages,
              worker,
              activity,
              effective_kind,
              effective_issue,
              version,
              epoch,
              observed_epoch,
              conv_tail
            )
        end

      Conversations.proactive_reflection_task?(conversation) ->
        decide_proactive_reflection_stop(
          state,
          messages,
          ids,
          worker,
          activity,
          effective_kind,
          effective_issue,
          version,
          conv_tail,
          msg_tail
        )

      true ->
        case decide_stop(messages, ids, effective_kind, effective_issue, version) do
          {:same_version_nudge, epoch, nudge} ->
            ctx = {effective_kind, effective_issue, version, epoch, nudge, msg_tail}
            resolve_same_version_nudge(state, conversation, worker, ids, ctx)

          decision ->
            {decision, msg_tail}
        end
    end
  end

  defp resolve_same_version_nudge(state, conv, w, ids, {kind, issue, ver, epoch, nudge, tail}) do
    {sseq, pid, aid, sid} = {w[:stop_source_seq], w.participant_id, w.agent_id, w.session_id}
    {cid, owner, quiet, nseq} = {state.conversation_id, state.owner, ids.quiet_seq, nudge["seq"]}

    with {:seq, true} <-
           {:seq,
            standard_router_task?(state) and is_integer(sseq) and is_integer(nseq) and
              sseq >= nseq},
         :ready <- nudge_grace_status(nudge),
         {:ok, src_id} <- ConversationSourceIdentity.encode(cid, nudge["message_id"], pid, nil),
         {:pg, {:ok, true}} <-
           {:pg, AgentDelivery.external_shell_input_committed?(aid, sid, src_id)},
         {:ok, fresh} <- ConversationActor.get_conversation(owner),
         true <-
           standard_router_conv?(fresh) and
             fresh["task_worker_agent_id"] == state.worker_agent_id and
             fresh["run_ended_seq"] == conv["run_ended_seq"] and
             get_in(fresh, ["metadata", @quiet_key, pid]) == quiet and
             fresh["created_by_agent_id"] == state.delegator_agent_id,
         {:ok, %{"workers" => roster}} <- ConversationActor.task_worker_identities(owner),
         %{"agent_id" => ^aid, "payload" => %{"session_id" => ^sid}} = m <-
           Enum.find(roster, &(&1["participant_id"] == pid)),
         true <- ConversationSource.receives_messages?(m),
         {:act, {:ok, act}} <- {:act, SessionActivity.get(aid, sid)},
         {:ok, ^kind, ^ver, ^issue} <- monitored(act),
         ^sseq <- worker_source_seq(state, act, w),
         {:ok, msgs} <- read_timeout_messages(state, fresh["run_ended_seq"]),
         {:same_version_nudge, ^epoch, ^nudge} <- decide_stop(msgs, ids, kind, issue, ver) do
      guard = %{
        "expected_worker_agent_id" => state.worker_agent_id,
        "expected_target_worker_agent_id" => aid,
        "expected_worker_session_id" => sid,
        "expected_run_ended_seq" => fresh["run_ended_seq"],
        "expected_tail_seq" => fresh["message_tail_seq"],
        "expected_membership_revision" => fresh["membership_revision"] || 0,
        "target_participant_id" => pid,
        "expected_quiet_seq" => quiet
      }

      {{:notify, epoch, {:guarded, @external_unconfirmed_reason, guard}}, tail_of(msgs)}
    else
      err -> nudge_err(err, tail)
    end
  end

  defp nudge_err({:wait_grace, _} = wait, _tail), do: wait
  defp nudge_err({:pg, {:ok, false}}, tail), do: {:none, tail}
  defp nudge_err({:pg, {:error, :agent_delivery_not_configured}}, tail), do: {:none, tail}
  defp nudge_err(r, tail) when r in [{:seq, false}, {:error, :invalid_id}], do: {:none, tail}
  defp nudge_err({:error, :not_found}, _tail), do: :stale
  defp nudge_err({:pg, {:error, _}}, _tail), do: :evidence_retry
  defp nudge_err({:error, _}, _tail), do: :evidence_retry
  defp nudge_err({:act, {:error, r}}, _), do: if(perm_err?(r), do: :stale, else: :evidence_retry)
  defp nudge_err(_, _tail), do: :stale

  defp nudge_grace_status(nudge) do
    raw = nudge["created_at"]
    ms = if is_binary(raw), do: iso_ms(raw), else: timestamp_ms(raw)
    d = if is_integer(ms), do: grace_ms() - (now() - ms), else: 0
    if d > 0 and d <= grace_ms(), do: {:wait_grace, d}, else: :ready
  end

  defp iso_ms(v) do
    with {:ok, dt, _} <- DateTime.from_iso8601(v), do: DateTime.to_unix(dt, :millisecond)
  end

  defp decide_proactive_reflection_stop(
         state,
         messages,
         ids,
         worker,
         activity,
         effective_kind,
         effective_issue,
         version,
         conv_tail,
         msg_tail
       ) do
    case decide_stop(messages, ids, effective_kind, effective_issue, version) do
      :none ->
        {:none, msg_tail}

      {:review, _epoch, _result_seq, _result_at} = review ->
        {review, msg_tail}

      decision ->
        epoch = elem(decision, 1)

        case worker_consumed_status(state, worker, activity, epoch) do
          :consumed ->
            {status, reason} =
              case decision do
                {:notify, ^epoch, "worker_task_failure"} ->
                  {"failed", "worker_task_failure"}

                {:notify, ^epoch, issue}
                when effective_kind == :error and effective_issue in @blocking_failure_issues ->
                  {"failed", to_string(issue)}

                _other ->
                  {"completed", "quiet_reflection"}
              end

            {{:quiet_reflection_settle, epoch, status, reason, conv_tail}, conv_tail}

          :retry ->
            :retry

          _not_consumed_or_unavailable ->
            {:none, conv_tail}
        end
    end
  end

  defp decide_tracked_external_stop(
         state,
         messages,
         worker,
         activity,
         effective_kind,
         effective_issue,
         version,
         epoch,
         observed_epoch,
         conv_tail
       )
       when epoch > 0 do
    epoch_mismatch? = is_integer(observed_epoch) and observed_epoch != epoch
    consumed_status = worker_consumed_status(state, worker, activity, epoch)

    cond do
      epoch_mismatch? or consumed_status == :not_consumed ->
        if not Map.get(worker, :subscribed?, true) do
          :retry
        else
          {:none, conv_tail}
        end

      consumed_status == :retry ->
        :retry

      true ->
        bounded_messages =
          Enum.filter(messages, &(not is_integer(&1["seq"]) or &1["seq"] <= conv_tail))

        {decide_unanswered_epoch(
           bounded_messages,
           epoch,
           worker.participant_id,
           effective_kind,
           effective_issue,
           version
         ), conv_tail}
    end
  end

  defp decide_tracked_external_stop(
         _state,
         _messages,
         _worker,
         _activity,
         _effective_kind,
         _effective_issue,
         _version,
         _epoch,
         _observed_epoch,
         conv_tail
       ),
       do: {:none, conv_tail}

  defp worker_consumed_status(state, worker, activity, epoch) do
    cid = state.conversation_id

    case Map.fetch(activity, "_conversation_sources") do
      {:ok, sources} when is_map(sources) ->
        source_consumed_status(sources[worker.participant_id], cid, epoch)

      _ ->
        case SalixIM.Ports.AgentDelivery.conversation_progress(
               worker.agent_id,
               worker.session_id,
               worker.participant_id
             ) do
          {:ok, source} ->
            source_consumed_status(source, cid, epoch)

          {:error, :agent_delivery_not_configured} ->
            :unavailable

          {:error, _reason} ->
            :retry
        end
    end
  end

  defp source_consumed_status(%{"conversation_id" => cid, "seq" => seq}, cid, epoch)
       when is_integer(seq) and seq >= epoch,
       do: :consumed

  defp source_consumed_status(_source, _cid, _epoch), do: :not_consumed

  defp decide_unanswered_epoch(messages, epoch, worker_pid, kind, issue, version) do
    seq = fn m -> if is_integer(m["seq"]), do: m["seq"], else: 0 end
    watch_type = fn m -> get_in(m, ["metadata", "message_type"]) end
    nudged_version = fn m -> get_in(m, ["metadata", "task_worker_watch", "activity_version"]) end
    for_this_worker? = &watch_for_worker?(&1, worker_pid)
    since = fn pred -> Enum.any?(messages, fn m -> seq.(m) > epoch and pred.(m) end) end

    cond do
      since.(&(watch_type.(&1) == @notify_type and for_this_worker?.(&1))) ->
        :none

      kind == :error and issue in @blocking_failure_issues ->
        {:notify, epoch, issue}

      since.(
        &(watch_type.(&1) == @nudge_type and for_this_worker?.(&1) and
              nudged_version.(&1) == version)
      ) ->
        :none

      since.(&(watch_type.(&1) == @nudge_type and for_this_worker?.(&1))) ->
        {:notify, epoch, "stopped_after_reminder"}

      true ->
        {:nudge, epoch, nil}
    end
  end

  # `{:ok, state}`, or `:error` when a child Task that reports to its parent
  # Task did not go into review, so the stop is checked again.
  defp maybe_begin_deferred_primary_review(state, conversation, messages) do
    if Conversations.task_request_task?(conversation) and TaskRequestTask.tracked?(conversation) do
      case TaskRequestTask.active_pending_result(conversation) do
        {result_seq, _result_at} ->
          tail_seq = conversation["message_tail_seq"] || 0
          with :ok <- child_result_ready(state, tail_seq, result_seq), do: {:ok, state}

        nil ->
          {:ok, state}
      end
    else
      case Enum.find(state.workers, fn {_ref, w} -> w.primary? end) do
        {primary_ref, primary} ->
          ids = %{
            worker_participant_id: primary.participant_id,
            worker_agent_id: primary.agent_id,
            primary?: true,
            router_agent_id: state.delegator_agent_id,
            quiet_seq: get_in(conversation, ["metadata", @quiet_key, primary.participant_id]),
            task_request?: state.task_request?,
            quick_cua?: state.quick_cua?,
            qcc_epoch: get_in(conversation, ["metadata", "voice_turn_epoch"])
          }

          case decide(messages, ids, :stopped, nil, nil) do
            {:review, _epoch, result_seq, _result_at} when state.report_to_parent? ->
              with :ok <- child_result_ready(state, messages, result_seq), do: {:ok, state}

            {:review, epoch, result_seq, result_at} ->
              {:ok, begin_review(state, primary_ref, epoch, result_seq, result_at)}

            _ ->
              {:ok, state}
          end

        nil ->
          {:ok, state}
      end
    end
  end

  defp any_unsubscribed_worker?(%{workers: workers}) do
    Enum.any?(workers, fn {_ref, w} -> not Map.get(w, :subscribed?, true) end)
  end

  defp retry_unsubscribed_workers(%{workers: workers} = state) do
    updated =
      Map.new(workers, fn {{agent_id, session_id} = ref, w} ->
        if Map.get(w, :subscribed?, true) do
          {ref, w}
        else
          case SessionActivity.subscribe(agent_id, session_id) do
            :ok -> {ref, Map.put(w, :subscribed?, true)}
            {:error, _} -> {ref, w}
          end
        end
      end)

    %{state | workers: updated}
  end

  defp workers_idle_status(%{workers: workers}) do
    Enum.reduce_while(workers, :idle, fn {{agent_id, session_id}, _worker}, acc ->
      case SessionActivity.get(agent_id, session_id) do
        {:ok, %{"state" => s}} when s in ["stopped", "error", "idle"] ->
          {:cont, acc}

        # Unwoken secondary sessions have no SessionActivity row yet and are idle.
        {:error, :not_found} ->
          {:cont, acc}

        {:ok, _other} ->
          {:halt, :busy}

        {:error, _other} ->
          {:cont, :error}
      end
    end)
  end

  # The stage is not done until its Message is durable. A failed append is
  # retried on a short timer; the same token discipline as the grace timer
  # applies, so a later stop supersedes a pending retry.
  defp retry_later(state, ref, version, kind, issue) do
    worker = Map.fetch!(state.workers, ref)
    attempts = worker.attempts + 1

    if attempts > @max_attempts do
      Logger.warning(
        "task worker watch #{state.conversation_id}: giving up on stop #{version} after #{worker.attempts} failed appends"
      )

      worker = %{
        worker
        | stop: {:acted, version, kind, issue, nil, nil},
          attempts: 0
      }

      %{state | workers: Map.put(state.workers, ref, worker)}
    else
      token = Proc.make_ref()

      timer =
        SystemsClock.send_after(
          Proc.self(),
          {:task_worker_stopped_timeout, ref, version, token},
          @retry_base_ms * attempts
        )

      worker = %{
        worker
        | stop: {:retry, version, kind, issue, timer, token},
          attempts: attempts
      }

      %{state | workers: Map.put(state.workers, ref, worker)}
    end
  end

  @doc false
  # `:none`, `{:nudge, epoch, delegation_message_id}`, `{:notify, epoch, reason}` or
  # `{:review, epoch, result_seq, result_at_ms}` for the Task's recent
  # Messages, given the Worker's current stop (kind, issue, version).
  def decide(m, %{} = ids, k, i, v) when is_list(m), do: mask_nudge(decide_stop(m, ids, k, i, v))
  defp mask_nudge({:same_version_nudge, _, _}), do: :none
  defp mask_nudge(decision), do: decision

  defp decide_stop(messages, %{} = ids, kind, issue, version) when is_list(messages) do
    worker_pid = ids.worker_participant_id
    worker_agent = ids.worker_agent_id
    primary? = Map.get(ids, :primary?, true)

    by_worker? = fn m ->
      msg_pid = m["participant_id"]

      cond do
        is_binary(msg_pid) and msg_pid != "" and worker_pid != nil ->
          msg_pid == worker_pid

        true ->
          worker_agent != nil and m["agent_id"] == worker_agent
      end
    end

    messages =
      if epoch = Map.get(ids, :qcc_epoch) do
        Enum.filter(messages, fn m ->
          (m["seq"] || 0) >= epoch and
            (not by_worker?.(m) or SalixIM.QuickCuaTask.current_worker_message?(m, epoch))
        end)
      else
        messages
      end

    # Milestones alone show the Worker at work, not a reply: a Worker that
    # records a step and then fails still owes the Task its result.
    # A Task made from a Task Request takes the Worker's report that it
    # stopped without a result (`SalixAgent.WorkerTaskFailureReport`) for what
    # it says: no result. Other Tasks keep their existing review/Router handling.
    quick_cua? = Map.get(ids, :quick_cua?, false)
    failure_aware? = Map.get(ids, :task_request?, false) or quick_cua?

    seq = fn m -> if is_integer(m["seq"]), do: m["seq"], else: 0 end

    # The latest such report: what the Worker wrote before it (progress on
    # the way to a result it never reached) is no result either.
    failure_seq =
      if failure_aware?,
        do: messages |> Enum.filter(&failure_report?/1) |> Enum.map(seq) |> Enum.max(fn -> 0 end),
        else: 0

    replied? = fn m ->
      by_worker?.(m) and not SalixIM.ConversationMilestone.only_milestones?(m["content"]) and
        not (failure_aware? and (failure_report?(m) or seq.(m) <= failure_seq))
    end

    watch_type = fn m -> get_in(m, ["metadata", "message_type"]) end
    watch? = fn m -> watch_type.(m) in [@nudge_type, @notify_type, @status_type] end

    given? = fn m ->
      cond do
        worker_pid == nil ->
          true

        is_list(get_in(m, ["metadata", "wake_targets"])) ->
          worker_pid in get_in(m, ["metadata", "wake_targets"])

        true ->
          ConversationMessage.addressed_to?(worker_pid, m)
      end
    end

    # While a Loop runs, the Task's command, the Loop's wakes and people's
    # Messages are the Worker's work; the Router's other Messages there
    # (forwarding a run's result, a note) ask for nothing it must answer.
    loop_router = Map.get(ids, :loop_router_agent_id)

    loop_router_note? = fn m ->
      loop_router != nil and m["agent_id"] == loop_router and
        watch_type.(m) != "task_command"
    end

    # Passive context in a Collaborative Task is delivered without waking the
    # Worker, so it is not a delegation the Worker owes a result for.
    context_only? = fn m -> get_in(m, ["metadata", "context_only"]) == true end

    # Messages with `wake_reason == "all_sessions"` obligate ONLY the primary worker.
    non_obligated_all_sessions? = fn m ->
      not primary? and get_in(m, ["metadata", "wake_reason"]) == "all_sessions"
    end

    delegations =
      Enum.filter(
        messages,
        &(given?.(&1) and
            not (by_worker?.(&1) or watch?.(&1) or loop_router_note?.(&1) or
                   context_only?.(&1) or non_obligated_all_sessions?.(&1)))
      )

    latest_delegation = Enum.max_by(delegations, seq, fn -> nil end)
    epoch = if(latest_delegation, do: seq.(latest_delegation), else: 0)
    epoch_message_id = latest_delegation && latest_delegation["message_id"]

    since = fn pred -> Enum.any?(messages, fn m -> seq.(m) > epoch and pred.(m) end) end
    nudge? = fn m -> watch_type.(m) == @nudge_type end
    nudged_version = fn m -> get_in(m, ["metadata", "task_worker_watch", "activity_version"]) end

    for_this_worker? = &watch_for_worker?(&1, worker_pid)

    # Every delegation since the Worker's last result, or since the Router
    # was last told this Worker stopped, is one that the Worker settled
    # silently, up to the latest one (the epoch): `:quiet` when each is a
    # Loop run wake; `:follow_up` when the Router's follow-ups are among them
    # and the Worker has published a result, which the Router then reviews.
    quiet_seq = Map.get(ids, :quiet_seq)
    router = Map.get(ids, :router_agent_id)

    settled_floor =
      messages
      |> Enum.filter(
        &(replied?.(&1) or (watch_type.(&1) == @notify_type and for_this_worker?.(&1)))
      )
      |> Enum.map(seq)
      |> Enum.max(fn -> 0 end)

    open = Enum.filter(delegations, &(seq.(&1) > settled_floor))

    settled_kind =
      cond do
        not (is_integer(quiet_seq) and latest_delegation != nil and quiet_seq >= epoch) ->
          nil

        Enum.all?(open, &quiet_wake?/1) ->
          :quiet

        Enum.all?(open, &(quiet_wake?(&1) or router_follow_up?(&1, router))) and
            Enum.any?(messages, replied?) ->
          :follow_up

        true ->
          nil
      end

    same_version_nudge =
      Enum.find(
        Enum.reverse(messages),
        &(seq.(&1) > epoch and nudge?.(&1) and for_this_worker?.(&1) and
            nudged_version.(&1) == version)
      )

    cond do
      # Nothing given, nothing published: the Worker owes no result.
      delegations == [] and not Enum.any?(messages, by_worker?) ->
        :none

      # A direct QCC Worker that stopped on a blocking error (e.g. model_unavailable,
      # quota_exhausted) must fail even if it emitted an earlier progress note and the
      # failure report failed to persist.
      quick_cua? and kind == :error and issue in @blocking_failure_issues ->
        {:notify, epoch, issue}

      since.(replied?) ->
        review(messages, epoch, epoch, replied?, seq)

      settled_kind == :quiet ->
        :none

      settled_kind == :follow_up ->
        review(messages, epoch, 0, replied?, seq)

      since.(&(watch_type.(&1) == @notify_type and for_this_worker?.(&1))) ->
        :none

      # The runtime reported this delegation's Worker stopped without a
      # result: no reminder brings one back.
      failure_seq > epoch ->
        {:notify, epoch, "worker_task_failure"}

      kind == :error and issue in @blocking_failure_issues ->
        {:notify, epoch, issue}

      # The reminder answered this very stop: nothing new has happened, even
      # if a restarted actor is seeing the stop for the first time.
      same_version_nudge != nil ->
        {:same_version_nudge, epoch, same_version_nudge}

      since.(&(nudge?.(&1) and for_this_worker?.(&1))) ->
        {:notify, epoch, "stopped_after_reminder"}

      true ->
        {:nudge, epoch, epoch_message_id}
    end
  end

  defp tail_of(messages),
    do: Enum.reduce(messages, 0, &max(&2, if(is_integer(&1["seq"]), do: &1["seq"], else: 0)))

  @doc "Whether a Worker's Message is its report that it stopped without a result."
  def failure_report?(message), do: get_in(message, ["metadata", "worker_task_failure"]) == true

  # Any Worker's latest result above `floor`, unless the Router was already
  # told about that very result. No primary/secondary distinction.
  defp review(messages, epoch, floor, replied?, seq) do
    result =
      messages
      |> Enum.filter(&(seq.(&1) > floor and replied?.(&1)))
      |> Enum.max_by(seq)

    result_seq = seq.(result)

    notified? =
      Enum.any?(messages, fn m ->
        get_in(m, ["metadata", "message_type"]) == @status_type and
          get_in(m, ["metadata", "task_worker_watch", "result_seq"]) == result_seq
      end)

    case timestamp_ms(result["created_at"]) do
      result_at when is_integer(result_at) and not notified? ->
        {:review, epoch, result_seq, result_at}

      _ ->
        :none
    end
  end

  # -- pending status ------------------------------------------------------------

  @doc """
  Whether Task `conversation` has a silent Router and goes into review by
  itself once its Worker published a result: a Worker's child Task that
  reports to its parent Task (`SalixIM.ChildTaskReport`), a cross-Swarm
  ask's Task (`SalixIM.CrossSwarmAskTask`), a Dreaming run's Task, a group
  triage investigation's Task (`SalixIM.GroupTriageTask`), or a Task made from
  another person's Task Request (`SalixIM.TaskRequestTask`).
  """
  def self_reviewing?(conversation),
    do:
      SalixIM.ChildTaskReport.reports_to_parent?(conversation) or
        SalixIM.Conversations.cross_swarm_ask_task?(conversation) or
        SalixIM.Conversations.cxo_dreaming_task?(conversation) or
        SalixIM.Conversations.group_triage_task?(conversation) or
        SalixIM.Conversations.task_request_task?(conversation) or
        SalixIM.Conversations.quick_cua_task?(conversation)

  @doc false
  # Recurring Tasks stay active between runs, and legacy Workflow and Triage
  # Tasks have their status set by their own product flow, not the Router.
  def router_decides_status?(conversation) do
    not scheduled?(conversation) and is_nil(conversation["workflow"]) and
      not is_map(get_in(conversation, ["source_refs", "triage_investigation"]))
  end

  defp scheduled?(conversation) do
    case get_in(conversation, ["schedule", "schedule_id"]) do
      schedule_id when is_binary(schedule_id) -> String.trim(schedule_id) != ""
      _ -> false
    end
  end

  defp begin_review(%{review: %{result_seq: result_seq}} = state, _ref, _epoch, result_seq, _at),
    do: state

  defp begin_review(state, worker_ref, epoch, result_seq, result_at) do
    state = end_review(state)

    with delegator when is_binary(delegator) and delegator != "" <- state.delegator_agent_id,
         {:ok, router} <- ConversationActor.get_agent_participant(state.owner, delegator),
         session_id when is_binary(session_id) and session_id != "" <-
           get_in(router, ["payload", "session_id"]),
         :ok <- SessionActivity.subscribe(delegator, session_id) do
      router_pid = router["participant_id"]

      router_woken? =
        case Conversations.list_group_conversation_messages(
               state.group_id,
               state.conversation_id,
               tail: @messages_window
             ) do
          {:ok, msgs} ->
            case Enum.find(msgs, &(&1["seq"] == result_seq)) do
              %{"metadata" => %{"wake_targets" => targets}} when is_list(targets) ->
                router_pid in targets

              _ ->
                true
            end

          _ ->
            true
        end

      %{
        state
        | router_ref: {delegator, session_id},
          router_participant_id: router_pid,
          review: %{
            worker_ref: worker_ref,
            epoch: epoch,
            result_seq: result_seq,
            result_at: result_at,
            router_woken?: router_woken?,
            phase: :waiting,
            attempts: 0
          }
      }
      |> refresh_router()
    else
      other ->
        Logger.warning(
          "task worker watch #{state.conversation_id}: cannot watch the Router for result #{result_seq}: #{inspect(other)}"
        )

        state
    end
  end

  defp end_review(state), do: %{release_router(state) | review: nil}

  # The result was reported (or given up on): keep its `result_seq` so the
  # same result is not reviewed again, but stop following the Router.
  defp finish_review(%{review: review} = state),
    do: %{release_router(state) | review: %{review | phase: :acted}}

  defp release_router(%{router_ref: nil} = state), do: cancel_review(state)

  defp release_router(%{router_ref: {agent_id, session_id}} = state) do
    _ = SessionActivity.unsubscribe(agent_id, session_id)
    %{cancel_review(state) | router_ref: nil, router_participant_id: nil}
  end

  defp cancel_review(%{review: %{phase: {:scheduled, _version, timer, _token}}} = state)
       when is_reference(timer) do
    SystemsClock.cancel_timer(timer)
    state
  end

  defp cancel_review(state), do: state

  defp refresh_router(
         %{review: %{phase: phase} = review, router_ref: {agent_id, session_id}} = state
       )
       when phase != :acted do
    case SessionActivity.get(agent_id, session_id) do
      {:ok, activity} when is_map(activity) ->
        case router_settled(activity, review.result_at, Map.get(review, :router_woken?, true)) do
          {:ok, version} -> schedule_review(state, version, activity)
          :busy -> %{cancel_review(state) | review: %{review | phase: :waiting}}
        end

      _ ->
        state
    end
  end

  defp refresh_router(state), do: state

  # The Router stopped no earlier than the result was published, so its last
  # turn had the result to act on. Session timestamps may be whole seconds,
  # so the result time is floored to its second: a Router that stopped up to
  # a second before the result also counts. Delivering the result then wakes
  # the Router within the grace, which changes the activity version, and the
  # timeout re-checks that version before notifying.
  defp router_settled(%{"state" => "stopped", "version" => version}, _result_at, false)
       when is_binary(version) and version != "" do
    {:ok, version}
  end

  defp router_settled(%{"state" => "stopped", "version" => version} = activity, result_at, true)
       when is_binary(version) and version != "" do
    case timestamp_ms(activity["updated_at"]) do
      at when is_integer(at) and at >= div(result_at, 1_000) * 1_000 -> {:ok, version}
      _ -> :busy
    end
  end

  defp router_settled(_activity, _result_at, _router_woken?), do: :busy

  defp schedule_review(%{review: %{phase: {:scheduled, version, _, _}}} = state, version, _),
    do: state

  defp schedule_review(state, version, activity),
    do: arm_review(cancel_review(state), version, remaining_grace(activity))

  defp arm_review(%{review: review} = state, version, delay) do
    token = Proc.make_ref()

    timer =
      SystemsClock.send_after(
        Proc.self(),
        {:task_status_pending_timeout, state.router_ref, version, token},
        delay
      )

    %{state | review: %{review | phase: {:scheduled, version, timer, token}}}
  end

  defp handle_review_timeout(%{review: review} = state, version) do
    {agent_id, session_id} = state.router_ref
    result_seq = review.result_seq

    with {:ok, %{"kind" => "agent_task", "status" => "active"} = conversation} <-
           ConversationActor.get_conversation(state.owner),
         true <- conversation["task_worker_agent_id"] == state.worker_agent_id,
         loop_result = SalixIM.TaskLoop.get(state.group_id, state.conversation_id),
         false <- loop_running_active?(loop_result),
         :idle <- workers_idle_status(state),
         %{} = worker <- Map.get(state.workers, review.worker_ref),
         {:ok, messages} <-
           Conversations.list_group_conversation_messages(
             state.group_id,
             state.conversation_id,
             tail: @messages_window
           ),
         messages =
           SalixIM.TaskConversationInput.run_messages(messages, conversation["run_ended_seq"]),
         ids = %{
           worker_participant_id: worker.participant_id,
           worker_agent_id: worker.agent_id,
           primary?: worker.primary?,
           router_agent_id: state.delegator_agent_id,
           quiet_seq: get_in(conversation, ["metadata", @quiet_key, worker.participant_id])
         },
         {:review, epoch, ^result_seq, _at} <- decide(messages, ids, :stopped, nil, nil),
         {:ok, activity} <- SessionActivity.get(agent_id, session_id),
         {:ok, ^version} <-
           router_settled(activity, review.result_at, Map.get(review, :router_woken?, true)) do
      {:ok, loop_view} = loop_result

      case send_status_pending(state, epoch, result_seq, loop_view) do
        :ok ->
          finish_review(state)

        :error ->
          retry_review(state, version)
      end
    else
      # The Router decided the status, or the Task is gone.
      {:ok, %{} = _not_active_task} ->
        state |> end_review() |> do_reconcile()

      {:error, :not_found} ->
        state |> end_review() |> do_reconcile()

      # The Router started another turn; wait for it to stop again.
      :busy ->
        refresh_router(state)

      {:ok, version} when is_binary(version) ->
        refresh_router(state)

      :error ->
        retry_review(state, version)

      {:error, _reason} ->
        retry_review(state, version)

      _changed ->
        # A new delegation, another Worker, a Loop that runs again, or this
        # result was already reported.
        end_review(state)
    end
  end

  # The child Task's Worker published a result and every Worker is idle: the
  # Task goes into review, unless a Message came after the ones read
  # (`SalixIM.ConversationActor.child_result_ready/3`); then it is read again.
  defp child_result_ready(state, messages, result_seq) when is_list(messages),
    do: child_result_ready(state, tail_of(messages), result_seq)

  defp child_result_ready(state, tail_seq, result_seq) when is_integer(tail_seq) do
    case put_child_in_review(state, tail_seq, result_seq) do
      {:ok, "ready_for_review"} ->
        :ok

      other ->
        Logger.warning(
          "task worker watch #{state.conversation_id}: child Task not put in review: #{inspect(other)}"
        )

        :error
    end
  end

  # Test seam, as `append_system_message/3`'s: `true` refuses the next one.
  defp put_child_in_review(state, tail_seq, result_seq) do
    case SystemsRuntime.get_env(:salix_im, :task_worker_watch_fail_next_review) do
      true ->
        SystemsRuntime.delete_env(:salix_im, :task_worker_watch_fail_next_review)
        {:error, :injected_review_failure}

      _none ->
        ConversationActor.child_result_ready(state.owner, tail_seq, result_seq)
    end
  end

  defp read_timeout_messages(state, run_ended_seq) do
    with {:ok, tail_messages} <-
           Conversations.list_group_conversation_messages(
             state.group_id,
             state.conversation_id,
             tail: @messages_window
           ) do
      {:ok, SalixIM.TaskConversationInput.run_messages(tail_messages, run_ended_seq)}
    end
  end

  defp retry_review(%{review: review} = state, version) do
    attempts = review.attempts + 1

    if attempts > @max_attempts do
      Logger.warning(
        "task worker watch #{state.conversation_id}: giving up on status notice for result #{review.result_seq}"
      )

      finish_review(state)
    else
      %{state | review: %{review | attempts: attempts}}
      |> arm_review(version, @retry_base_ms * attempts)
    end
  end

  defp send_status_pending(state, epoch, result_seq, loop_view) do
    send_watch_message(
      state,
      state.router_participant_id,
      "task-worker-watch:status:#{result_seq}",
      @status_type,
      status_pending_content(loop_view),
      %{"epoch_seq" => epoch, "result_seq" => result_seq}
    )
  end

  # `salix.tasks.interrupted.total` (`Salix.Telemetry`): the Worker stopped and
  # the Task holds neither its result nor a failure notice (a Worker's own
  # failure report is a reply, so `decide/5` never gets here after one).
  # Counted once per delegation, at its first Message: the reminder, or the
  # Router's notice when the runtime cannot run the Worker. The notice after
  # a reminder is the same stop. A crash between the append and this count
  # loses the count; a restarted actor finds the appended stage and does not
  # count it (`decide/5`, or `act/8` for a child Task's report to its parent).
  defp count_interruption({:nudge, _epoch, _message_id}, _messages, _worker),
    do: interrupted(:no_result)

  # A silent Router's Task carries the tail its stop was judged on; it counts the same.
  defp count_interruption(
         {:notify, epoch, reason, _tail_seq, _interruption_seq},
         messages,
         worker
       ),
       do: count_interruption({:notify, epoch, reason}, messages, worker)

  defp count_interruption({:notify, epoch, reason, _tail_seq}, messages, worker),
    do: count_interruption({:notify, epoch, reason}, messages, worker)

  defp count_interruption({:notify, epoch, reason}, messages, worker)
       when reason in @blocking_failure_issues do
    if reminded?(messages, epoch, worker), do: :ok, else: interrupted(:runtime_blocked)
  end

  defp count_interruption(_decision, _messages, _worker), do: :ok

  defp reminded?(messages, epoch, worker) do
    Enum.any?(messages, fn m ->
      is_integer(m["seq"]) and m["seq"] > epoch and
        get_in(m, ["metadata", "message_type"]) == @nudge_type and
        watch_for_worker?(m, worker.participant_id)
    end)
  end

  # A watch Message `m` is about the Worker `worker_pid` (any, for `nil`).
  defp watch_for_worker?(m, worker_pid) do
    target_pid = get_in(m, ["metadata", "task_worker_watch", "target_participant_id"])

    cond do
      worker_pid == nil ->
        true

      is_binary(target_pid) and target_pid != "" ->
        target_pid == worker_pid

      get_in(m, ["metadata", "message_type"]) == @nudge_type and
          is_list(get_in(m, ["delivery_filter", "participant_ids"])) ->
        worker_pid in get_in(m, ["delivery_filter", "participant_ids"])

      true ->
        true
    end
  end

  defp interrupted(reason) do
    SystemsRuntime.Telemetry.execute([:salix, :task, :interrupted], %{count: 1}, %{
      kind: :worker,
      reason: reason
    })
  end

  # `:ok`, `:none` or `:error`; only `:error` leaves the stage open.
  defp act(_state, _ref, _worker, :none, _version, _issue, _activity, _loop_result, _opts),
    do: :none

  defp act(
         state,
         _ref,
         _worker,
         {:quiet_reflection_settle, _epoch, status, reason, tail_seq},
         _version,
         _issue,
         _activity,
         _loop_result,
         _opts
       ) do
    case ConversationActor.proactive_reflection_worker_stopped(state.owner, tail_seq, status) do
      {:ok, ^status} ->
        if status == "failed" do
          Logger.warning(
            "task worker watch #{state.conversation_id}: proactive reflection failed quietly (#{reason})"
          )
        end

        :ok

      {:ok, "active"} ->
        :stale

      {:ok, _other_terminal} ->
        :none

      {:error, _reason} ->
        :error
    end
  end

  defp act(
         state,
         _ref,
         worker,
         {:nudge, epoch, reply_to_message_id},
         version,
         issue,
         _activity,
         _loop_result,
         opts
       ) do
    key =
      if worker.primary?,
        do: "task-worker-watch:nudge:#{epoch}",
        else: "task-worker-watch:nudge:#{epoch}:#{worker.participant_id}"

    send_watch_message(
      state,
      worker.participant_id,
      key,
      @nudge_type,
      nudge_content(issue, opts),
      %{
        "epoch_seq" => epoch,
        "activity_version" => version,
        "issue" => issue,
        "target_participant_id" => worker.participant_id
      },
      reply_to_message_id: reply_to_message_id
    )
  end

  # A child Task that reports to its parent Task: its parent's Worker is told
  # instead of the silent Router. Nothing is recorded in the child Task, so
  # `decide/5` notifies again on each later stop and after a restart: `:none`
  # when the parent Task already holds this delegation's report.
  defp act(
         %{report_to_parent?: true} = state,
         ref,
         worker,
         {:notify, epoch, reason, tail_seq},
         version,
         issue,
         activity,
         loop_result,
         opts
       ),
       do:
         act(
           state,
           ref,
           worker,
           {:notify, epoch, reason, tail_seq, nil},
           version,
           issue,
           activity,
           loop_result,
           opts
         )

  defp act(
         %{report_to_parent?: true} = state,
         _ref,
         _worker,
         {:notify, epoch, reason, tail_seq, interruption_seq},
         _version,
         _issue,
         _activity,
         _loop_result,
         _opts
       ) do
    opts = if is_integer(interruption_seq), do: [interruption_seq: interruption_seq], else: []

    with {:ok, conversation} <- ConversationActor.get_conversation(state.owner),
         reported when reported in [:ok, :unchanged] <-
           SalixIM.ChildTaskReport.notify_parent_stopped(conversation, reason, epoch),
         :ok <- SalixIM.CrossSwarmAskTask.stopped(conversation, reason),
         :ok <- SalixIM.GroupTriageTask.stopped(conversation, reason),
         qcc_failed when qcc_failed in [:ok, :unchanged] <-
           SalixIM.QuickCuaTask.stopped(state.owner, conversation, reason, tail_seq),
         failed when failed in [:ok, :unchanged] <-
           TaskRequestTask.stopped(state.owner, conversation, reason, tail_seq, opts) do
      if reported == :ok or qcc_failed == :ok or failed == :ok, do: :ok, else: :none
    else
      _error -> :error
    end
  end

  defp act(
         state,
         ref,
         worker,
         {:notify, epoch, reason},
         version,
         issue,
         activity,
         loop_result,
         _opts
       ) do
    {reason, guard} = unwrap_reason(reason)

    with delegator when is_binary(delegator) and delegator != "" <- state.delegator_agent_id,
         {:ok, participant} <- ConversationActor.get_agent_participant(state.owner, delegator) do
      key =
        if worker.primary?,
          do: "task-worker-watch:notify:#{epoch}",
          else: "task-worker-watch:notify:#{epoch}:#{worker.participant_id}"

      result =
        send_watch_message(
          state,
          participant["participant_id"],
          key,
          @notify_type,
          notify_content(reason, activity, loop_state: loop_stop_state(loop_result)),
          %{
            "epoch_seq" => epoch,
            "activity_version" => version,
            "issue" => issue,
            "reason" => reason,
            "target_participant_id" => worker.participant_id
          },
          watch_guard: guard
        )

      if result == :ok and state.qq_card? do
        ConversationActor.notify_qq_task_activity(state.owner, ref, activity)
      end

      result
    else
      other ->
        Logger.warning(
          "task worker watch #{state.conversation_id}: no Router participant to notify: #{inspect(other)}"
        )

        :error
    end
  end

  defp unwrap_reason({:guarded, reason, guard}), do: {reason, guard}
  defp unwrap_reason(reason), do: {reason, nil}

  @doc false
  # A watch Message into the Task of `ids` (`owner`, `group_id`,
  # `conversation_id`: this actor's state, or `SalixIM.StationTaskWatch`'s,
  # which reminds and notifies with the same Messages for a station Task).
  def send_watch_message(
        %{owner: _} = state,
        participant_id,
        key,
        type,
        content,
        facts,
        opts \\ []
      ) do
    attrs =
      %{
        "idempotency_key" => key,
        "role_label" => "runtime",
        "content" => content,
        "metadata" => %{"message_type" => type, "task_worker_watch" => facts}
      }
      |> maybe_put_reply_to(opts[:reply_to_message_id])

    attrs = if g = opts[:watch_guard], do: Map.put(attrs, "watch_guard", g), else: attrs

    case append_system_message(state, participant_id, attrs) do
      {:ok, _message} ->
        CommaLog.log("task_worker_watch_message", %{
          group_id: state.group_id,
          conversation_id: state.conversation_id,
          message_type: type,
          epoch_seq: facts["epoch_seq"],
          issue: facts["issue"]
        })

        :ok

      {:error, :stale_watch_state} ->
        :stale

      {:error, {:watch_guard_read_failed, r}} ->
        Logger.warning("task worker watch #{state.conversation_id}: guard read: #{inspect(r)}")
        :evidence_retry

      {:error, reason} ->
        Logger.warning(
          "task worker watch #{state.conversation_id}: #{type} append failed: #{inspect(reason)}"
        )

        :error
    end
  end

  defp maybe_put_reply_to(attrs, message_id)
       when is_binary(message_id) and message_id != "",
       do: Map.put(attrs, "reply_to_message_id", message_id)

  defp maybe_put_reply_to(attrs, _message_id), do: attrs

  # Test seam: injected append failures (`true`: the next one; an integer:
  # that many in a row), to exercise the retry path.
  defp append_system_message(state, participant_id, attrs) do
    case SystemsRuntime.get_env(:salix_im, :task_worker_watch_fail_next_append) do
      left when left == true or left == 1 ->
        SystemsRuntime.delete_env(:salix_im, :task_worker_watch_fail_next_append)
        {:error, :injected_append_failure}

      left when is_integer(left) and left > 1 ->
        SystemsRuntime.put_env(:salix_im, :task_worker_watch_fail_next_append, left - 1)
        {:error, :injected_append_failure}

      _none ->
        ConversationActor.send_system_message(state.owner, participant_id, attrs)
    end
  end

  @doc false
  # Also `SalixIM.StationTaskWatch`'s, for a Task whose Worker is a station's.
  def status_pending_content(loop_view \\ nil)

  def status_pending_content(%{"trigger" => %{}, "status" => "ended"} = view) do
    reason = view["ended_reason"] || "ended"

    "The Worker published its result in this Task and stopped, and your last turn ended " <>
      "with the Task still active, so nobody is working on it. This Task's previous Background " <>
      "Loop has already ended (#{reason}), so it is no longer automated and will not run again " <>
      "on its own. Decide its status now with im_api.internal.update_conversation: " <>
      "ready_for_review when the result reached the requester and a person still needs to review " <>
      "or decide; completed when delivered with nothing left; failed when it cannot finish. " <>
      "Or send the Worker new instructions, or if the requester asked to restore the recurring " <>
      "schedule, call im_api.internal.task.update with loop and command. Keep it active only if " <>
      "it is waiting for a person's answer. Do not resend a result you already delivered."
  end

  def status_pending_content(%{"trigger" => %{}, "status" => "pending"}) do
    "The Worker published its result in this Task and stopped, and your last turn ended " <>
      "with the Task still active, so nobody is working on it. This Task's requested Background " <>
      "Loop is still pending (never created), so nothing will run on its own until the Worker " <>
      "creates it. Send the Worker new instructions with im_api.internal.send_message to finish " <>
      "setting up the Loop, or end the Task with im_api.internal.update_conversation (cancelled " <>
      "or failed ends the requested Loop). Keep it active only if it is waiting for a person's " <>
      "answer. Do not resend a result you already delivered."
  end

  def status_pending_content(%{"trigger" => %{}, "status" => status} = view) do
    loop_state =
      case {status, view["paused_by"]} do
        {"paused", by} when is_binary(by) and by != "" -> "paused (#{by})"
        {state, _} -> state
      end

    "The Worker published its result in this Task and stopped, and your last turn ended " <>
      "with the Task still active, so nobody is working on it. This Task's Background Loop is " <>
      "currently #{loop_state} rather than running. Keep the Task active while the Loop stays " <>
      "paused or waiting to resume, send the Worker new instructions to resume or repair it, or " <>
      "end the Task with im_api.internal.update_conversation (completed, cancelled, or failed) " <>
      "only if the recurring Loop should stop for good. Do not resend a result you already delivered."
  end

  def status_pending_content(_loop_view) do
    "The Worker published its result in this Task and stopped, and your last turn ended " <>
      "with the Task still active, so nobody is working on it. Decide its status now with " <>
      "im_api.internal.update_conversation: ready_for_review when the result reached the " <>
      "requester and a person still needs to review or decide; completed only for a plain " <>
      "one-shot Task whose result was delivered with nothing left; failed when it cannot " <>
      "finish. Or send the Worker new instructions. Keep it active only if it is waiting for " <>
      "a person's answer. Do not resend a result you already delivered."
  end

  @doc false
  def nudge_content(issue, opts \\ [])

  def nudge_content("input_round_budget_parked", _opts) do
    "The runtime stopped your session: it used its whole round budget on the last input " <>
      "without publishing a result Message, and the Task is still active. Do not resume " <>
      "searching or checking. Publish exactly one result Message now: the result you have, or " <>
      "a failure Message that says what blocked you."
  end

  def nudge_content(nil, opts) when is_list(opts) do
    if Keyword.get(opts, :quiet_wakes_only?, false) do
      "Your session stopped without publishing a result Message in this Task, and the Task is " <>
        "still active. If you have a finding or scheduled report to deliver, publish exactly " <>
        "one result Message; if you verified nothing changed and no reply is needed, end this " <>
        "run quietly (with loop.quiet on an external runtime, or " <>
        "end_turn(outcome: \"done\", no_reply: true) on Salix); if blocked, publish a failure " <>
        "Message explaining what blocked you."
    else
      default_nudge_content()
    end
  end

  def nudge_content(_issue, _opts), do: default_nudge_content()

  defp default_nudge_content do
    "Your session stopped without publishing a result Message in this Task, and the Task is " <>
      "still active. Continue the work and publish exactly one result Message: the result, or " <>
      "a failure Message that says what blocked you. Do not stay silent."
  end

  defp quiet_wakes_only?(messages, ids) when is_list(messages) and is_map(ids) do
    worker_pid = Map.get(ids, :worker_participant_id)
    worker_agent = Map.get(ids, :worker_agent_id)
    primary? = Map.get(ids, :primary?, true)
    loop_router = Map.get(ids, :loop_router_agent_id)

    seq = fn m -> m["seq"] || 0 end
    watch_type = fn m -> get_in(m, ["metadata", "message_type"]) end
    watch? = fn m -> watch_type.(m) in [@nudge_type, @notify_type, @status_type] end

    by_worker? = fn m ->
      cond do
        is_binary(worker_pid) and worker_pid != "" and is_binary(m["participant_id"]) ->
          m["participant_id"] == worker_pid

        is_binary(worker_agent) and worker_agent != "" ->
          m["agent_id"] == worker_agent

        true ->
          false
      end
    end

    replied? = fn m ->
      by_worker?.(m) and not SalixIM.ConversationMilestone.only_milestones?(m["content"])
    end

    given? = fn m ->
      cond do
        is_nil(worker_pid) ->
          true

        get_in(m, ["metadata", "wake_reason"]) == "all_sessions" ->
          primary? and ConversationMessage.addressed_to?(worker_pid, m)

        is_list(get_in(m, ["metadata", "wake_targets"])) ->
          worker_pid in get_in(m, ["metadata", "wake_targets"])

        true ->
          ConversationMessage.addressed_to?(worker_pid, m)
      end
    end

    loop_router_note? = fn m ->
      loop_router != nil and m["agent_id"] == loop_router and watch_type.(m) != "task_command" and
        is_nil(m["task_loop_request"])
    end

    context_only? = fn m -> get_in(m, ["metadata", "context_only"]) == true end

    non_obligated_all_sessions? = fn m ->
      not primary? and get_in(m, ["metadata", "wake_reason"]) == "all_sessions"
    end

    delegations =
      Enum.filter(
        messages,
        &(given?.(&1) and
            not (by_worker?.(&1) or watch?.(&1) or loop_router_note?.(&1) or
                   context_only?.(&1) or non_obligated_all_sessions?.(&1)))
      )

    run_floor = Map.get(ids, :run_ended_seq) || 0

    settled_floor =
      messages
      |> Enum.filter(&(replied?.(&1) or stopped_for_worker?(&1, worker_pid)))
      |> Enum.map(seq)
      |> Enum.max(fn -> run_floor end)
      |> max(run_floor)

    open = Enum.filter(delegations, &(seq.(&1) > settled_floor))

    case messages do
      [%{"seq" => first_seq} | _] when is_integer(first_seq) -> first_seq <= settled_floor + 1
      _ -> false
    end and open != [] and Enum.all?(open, &quiet_wake?/1)
  end

  defp quiet_wakes_only?(_messages, _ids), do: false

  @doc false
  def notify_content(reason, activity, opts \\ [])

  def notify_content("subscription_authentication_required", _activity, opts) do
    loop_state = Keyword.get(opts, :loop_state)

    "#{notify_subject(loop_state)} is blocked (subscription_authentication_required): the " <>
      "workspace model subscription it uses needs reauthorization in Settings > Model & API. " <>
      "Tell the requester to reauthorize that subscription in Settings > Model & API. " <>
      "Do not wait_for it again or retry it until that changes. " <>
      blocked_notify_tail(loop_state, :fail_only)
  end

  def notify_content("provider_quota_exhausted", _activity, opts) do
    loop_state = Keyword.get(opts, :loop_state)

    "#{notify_subject(loop_state)} is blocked (provider_quota_exhausted): the model provider " <>
      "account it uses, the workspace's own API key or subscription, is out of credits or " <>
      "quota. Tell the requester to add funds or raise the limit with that provider; Comma " <>
      "credits do not fix this. Do not wait_for it again or retry it until that changes. " <>
      blocked_notify_tail(loop_state, :fail_only)
  end

  def notify_content("model_unavailable", _activity, opts) do
    loop_state = Keyword.get(opts, :loop_state)

    "#{notify_subject(loop_state)} is blocked (model_unavailable): it cannot use its configured " <>
      "model right now, and new instructions fail the same way. Tell the requester to choose " <>
      "another model for this Worker in Settings > Model & API, or, if the model service is " <>
      "temporarily out, to try again later. " <>
      "Do not wait_for it again or retry it until that changes. " <>
      blocked_notify_tail(loop_state, :fail_only)
  end

  def notify_content(reason, activity, opts) when reason in ~w(quota_exhausted rate_limited) do
    # The activity was re-read and version-fenced in handle_timeout. Carry its
    # bounded runtime diagnosis, including a provider reset time when present.
    detail = activity["status"] |> text() |> String.slice(0, 320)
    loop_state = Keyword.get(opts, :loop_state)

    "#{notify_subject(loop_state)} is blocked (#{reason}). #{detail} " <>
      "Tell the requester that the external Worker hit a usage limit and include the " <>
      "provider reset time if present; do not promise automatic recovery. " <>
      "Do not wait_for it again or retry it repeatedly while limited. " <>
      blocked_notify_tail(loop_state, :fail_or_retry)
  end

  def notify_content(reason, _activity, opts) when reason in @billing_denial_issues do
    loop_state = Keyword.get(opts, :loop_state)

    "#{notify_subject(loop_state)} is blocked by billing (#{reason}): the workspace cannot pay " <>
      "for the Worker's model requests. Tell the requester that the workspace is out of " <>
      "usage credits or its billing account is unavailable, and that they must add credits " <>
      "or fix billing before #{if(loop_state == :active, do: "runs", else: "the Task")} can continue. " <>
      "This is not a platform outage. Do not wait_for it again or retry it until billing changes. " <>
      blocked_notify_tail(loop_state, :fail_only)
  end

  def notify_content(@external_unconfirmed_reason, _activity, opts) do
    loop_state = Keyword.get(opts, :loop_state)

    "#{notify_subject(loop_state)} acknowledged the reminder on its external runtime, but no " <>
      "progress or result is confirmed (#{@external_unconfirmed_reason}); do not assume a crash. " <>
      "You are the Task creator and must decide: read the Task with " <>
      "im_api.internal.read_conversation, then send it follow-up instructions with " <>
      "im_api.internal.send_message, or report to the requester or reassign the work" <>
      external_unconfirmed_tail(loop_state) <> " Do not wait_for it again."
  end

  def notify_content(reason, activity, opts) do
    stopped_content(reason, Keyword.get(opts, :loop_state)) <> model_failure_note(activity)
  end

  defp external_unconfirmed_tail(loop_state) do
    case loop_state do
      :active ->
        " for this run; keep the Task active so its Background Loop stays scheduled. Mark it " <>
          "failed or cancelled with im_api.internal.update_conversation only to end the Loop for good."

      :paused ->
        ". Its Background Loop is paused, not ended; keep the Task active so it can resume. Mark " <>
          "it failed or cancelled with im_api.internal.update_conversation only to end the Loop for good."

      :failed ->
        ". Its Background Loop failed and will not run on its own; send instructions to repair " <>
          "it, or mark the Task failed or cancelled with im_api.internal.update_conversation to end it."

      :pending ->
        ". Its requested Background Loop is still pending (never created); send instructions to " <>
          "finish setup, or mark the Task failed with im_api.internal.update_conversation to end it."

      nil ->
        ". If the Task shows progress, do not assign the work again. Mark it failed with " <>
          "im_api.internal.update_conversation only if it cannot continue, or cancelled if asked to stop."
    end
  end

  # A Worker reminded after its model requests failed and failing again is
  # reported as `stopped_after_reminder`; the note keeps the model named.
  defp model_failure_note(%{"issue" => "model_connection_failed"}),
    do:
      " Its model requests failed (model_connection_failed): the model service may be " <>
        "unreachable, so retrying it at once may fail the same way."

  defp model_failure_note(_activity), do: ""

  defp stopped_content(reason, loop_state) do
    case loop_state do
      :active ->
        "The Worker for this Loop Task stopped without publishing a result for this run (#{reason}). " <>
          "You are the Task creator and must decide: send it new instructions with " <>
          "im_api.internal.send_message, keep the Task active so its Background Loop stays " <>
          "scheduled, or mark the Task failed or cancelled with im_api.internal.update_conversation " <>
          "only if the recurring Loop itself should end for good. Do not wait_for it again."

      :paused ->
        "The Worker for this Loop Task stopped without publishing a result (#{reason}). " <>
          "Its Background Loop is currently paused rather than running, and has not ended. " <>
          "Send it new instructions with im_api.internal.send_message to resume or repair the Loop, " <>
          "or mark the Task failed or cancelled with im_api.internal.update_conversation only if " <>
          "the recurring Loop should end for good. Do not wait_for it again."

      :failed ->
        "The Worker for this Loop Task stopped without publishing a result (#{reason}). " <>
          "Its Background Loop is currently stopped in a failed state rather than running, and has " <>
          "not ended. Send it new instructions with im_api.internal.send_message to repair the Loop, " <>
          "or mark the Task failed or cancelled with im_api.internal.update_conversation if the " <>
          "recurring Loop should end for good. Do not wait_for it again."

      :pending ->
        "The Worker for this Loop Task stopped without publishing a result (#{reason}) while its " <>
          "requested Background Loop is still pending (never created), so nothing will run on its " <>
          "own. Send it new instructions with im_api.internal.send_message to finish setup, or mark " <>
          "the Task failed or cancelled with im_api.internal.update_conversation (which ends the " <>
          "requested Loop). Do not wait_for it again."

      nil ->
        "The Worker for this Task stopped without publishing a result (#{reason}). " <>
          "You are the Task creator and must decide: send it new instructions with " <>
          "im_api.internal.send_message, mark the Task failed or cancelled with " <>
          "im_api.internal.update_conversation, or create a new Task. Do not wait_for it again."
    end
  end

  defp notify_subject(:active), do: "This run of the Loop Task"
  defp notify_subject(_other), do: "The Worker for this Task"

  defp blocked_notify_tail(:active, _mode) do
    "Keep the Task active so its Background Loop stays scheduled; only mark it " <>
      "failed or cancelled with im_api.internal.update_conversation if the " <>
      "requester asks to stop the recurring Loop (ending the Task ends its Loop for good)."
  end

  defp blocked_notify_tail(:paused, _mode) do
    "This Task's Background Loop is currently paused rather than running, but has not ended. " <>
      "Keep the Task active so the Loop can be resumed once resolved; only mark it failed or " <>
      "cancelled with im_api.internal.update_conversation if the requester asks to stop the " <>
      "recurring Loop for good."
  end

  defp blocked_notify_tail(:failed, _mode) do
    "This Task's Background Loop is currently stopped in a failed state rather than running, " <>
      "so nothing will run on its own once resolved until the Worker repairs it via " <>
      "im_api.internal.send_message; mark the Task failed or cancelled with " <>
      "im_api.internal.update_conversation if the recurring Loop should end for good."
  end

  defp blocked_notify_tail(:pending, _mode) do
    "This Task's requested Background Loop is still pending (never created), so nothing will " <>
      "run on its own once resolved until the Worker receives instructions again with " <>
      "im_api.internal.send_message, or mark the Task failed with " <>
      "im_api.internal.update_conversation (which ends the requested Loop)."
  end

  defp blocked_notify_tail(nil, :fail_or_retry) do
    "The Task has not completed; use im_api.internal.update_conversation to mark it failed, " <>
      "or explicitly arrange a later retry."
  end

  defp blocked_notify_tail(nil, :fail_only) do
    "The Task has not completed; use im_api.internal.update_conversation to mark it failed."
  end

  defp loop_running_active?({:ok, %{"status" => "active"} = view}),
    do: SalixIM.TaskLoop.running?(view)

  defp loop_running_active?({:ok, _view}), do: false
  defp loop_running_active?({:error, _reason}), do: true

  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "active"}}), do: :active
  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "paused"}}), do: :paused
  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "pending"}}), do: :pending
  defp loop_stop_state({:ok, %{"trigger" => %{}, "status" => "failed"}}), do: :failed
  defp loop_stop_state({:ok, _view}), do: nil
  defp loop_stop_state({:error, _reason}), do: :active

  defp now, do: SystemsClock.system_time(:millisecond)

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
