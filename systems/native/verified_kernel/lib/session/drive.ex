defmodule SalixVerifiedKernel.Session.Drive do
  @moduledoc """
  Session driver (`session_step` and `session_repair`) in pure Elixir.

  Sequences recovery, crash repair, activation, materialization, handover,
  model rounds, and `SalixVerifiedKernel.Session.Loop` over a resident Session
  handle while delegating host I/O effects back to the caller.
  """

  alias SalixVerifiedKernel.{AgentLoop, Session}
  alias SalixVerifiedKernel.Session.Loop

  @idle_machine %{"phase" => "idle"}
  @max_steps 4096

  @doc false
  def step(handle, {machine, event, _host}, read) do
    machine = if is_map(machine), do: machine, else: @idle_machine

    handle
    |> resume(machine, event, read)
    |> run_until_emit(handle, read, @max_steps)
  end

  def step(_handle, _args, _read), do: fail(:function_clause, [])

  @doc false
  def repair(handle, entry, read), do: repair_events(handle, entry, read)

  defp run_until_emit(_step, _handle, _read, 0), do: fail(:session_step_fuel, [])
  defp run_until_emit({:emit, machine, effect}, _handle, _read, _fuel), do: {machine, effect}

  defp run_until_emit({:next, machine, instr}, handle, read, fuel) do
    run_until_emit(run(handle, machine, instr, read), handle, read, fuel - 1)
  end

  # -- Held values --

  defp held(machine, key, read) do
    changed = get(machine, "held")

    if is_map(changed) and Map.has_key?(changed, key) do
      Map.get(changed, key)
    else
      if not is_function(read, 1), do: fail(:invalid_held, [])

      case read.({:held, key}) do
        bytes when is_binary(bytes) ->
          SalixVerifiedKernel.ensure_atoms_loaded()

          try do
            case :erlang.binary_to_term(bytes, [:safe, :used]) do
              {value, used} when used == byte_size(bytes) -> value
              _ -> fail(:invalid_held, ["trailing_bytes"])
            end
          rescue
            ArgumentError -> fail(:invalid_held, ["decode_error"])
          end

        _ ->
          fail(:invalid_held, [])
      end
    end
  end

  defp hold(machine, pairs) do
    existing = get(machine, "held")
    base = if is_map(existing), do: existing, else: %{}
    Map.put(machine, "held", Map.merge(base, pairs))
  end

  # -- Crash repair --

  defp restart_answer(handle, guard, {name, record} = request, read) when is_binary(name) do
    cond do
      name == "capability" ->
        case ask(handle, :capability_observation, record, read) do
          {observation, reason} ->
            if reason != nil do
              id = default(get(record, "tool_call_id"), map_get(record, :tool_call_id))
              observe_read({:capability_unknown, id, reason}, read)
            end

            observation

          _ ->
            fail(:invalid_observation, [])
        end

      name in ["encode_missing", "encode_external"] ->
        ask(handle, :restart_encode, request, read)

      true ->
        observe_restart(handle, guard, request, read)
    end
  end

  defp restart_answer(_handle, _guard, _request, _read),
    do: fail(:invalid_restart_request, [])

  defp observe_restart(_handle, guard, request, read),
    do: observe_read({:restart, request, guard}, read)

  defp repair_events(handle, entry, read) do
    live = default(get(entry, "live"), [])
    disposition = ask(handle, :recovery_policy, {:disposition, get(entry, "checkpoint")}, read)
    guard = as_list!(default(ask(handle, :guard_recovery, live, read), []))

    with_projected(handle, guard, fn recovered ->
      plan = ask(recovered, :restart_plan, {live, disposition}, read)
      run_restart_plan(recovered, guard, plan, read, @max_steps)
    end)
  end

  defp run_restart_plan(_recovered, _guard, _plan, _read, 0),
    do: fail(:restart_plan_fuel, [])

  defp run_restart_plan(recovered, guard, plan, read, fuel) do
    case plan do
      {:return, {events, next}} when is_list(events) ->
        {:ok, guard ++ events, next}

      {:return, result} ->
        {:error, error_reason(result)}

      {:perform, request, continuation} ->
        answer = restart_answer(recovered, guard, request, read)
        next = ask(recovered, :resume_restart, {continuation, answer}, read)
        run_restart_plan(recovered, guard, next, read, fuel - 1)

      _ ->
        fail(:invalid_restart_plan, [])
    end
  end

  defp observe_recovery(handle, machine, read) do
    ask(handle, :reconcile, machine |> get("entry") |> get("checkpoint"), read)
  end

  defp continues?(recovery) when is_map(recovery) do
    default(map_get(recovery, :action), get(recovery, "action")) == :continue
  end

  defp continues?(_recovery), do: false

  # -- Loop effects --

  defp split_commit([]), do: nil

  defp split_commit([{:commit, _, _, _} = effect | rest]), do: {effect, rest}

  defp split_commit([_effect | rest]), do: split_commit(rest)

  defp drain(machine) do
    case get(machine, "pending") do
      [effect | rest] ->
        machine = Map.put(machine, "pending", rest)

        case effect do
          :continue ->
            {:next, machine, {:loop, :continue}}

          {:notify, _, _} ->
            emit_in(Map.put(machine, "rebuild", :loop), "loop_io", effect)

          {:commit, _, _, _} ->
            emit_in(Map.put(machine, "rebuild", :loop), "loop_io", effect)

          {:set_timer, _, _} ->
            emit_in(Map.put(machine, "rebuild", :loop), "loop_io", effect)

          {:cancel_timer, _} ->
            emit_in(Map.put(machine, "rebuild", :loop), "loop_io", effect)

          {:fact, _} ->
            emit_in(machine, "loop_answer", effect)

          {:build_record, _} ->
            emit_in(machine, "loop_data", effect)

          {:run_tools, _, _} ->
            emit_in(machine, "loop_data", effect)

          {:store_results, _, _} ->
            emit_in(machine, "loop_data", effect)

          {:commit_planned_results, _, _} ->
            emit_in(machine, "loop_data", effect)

          {:materialize, _} ->
            {:next, machine, {:loop_end, effect}}

          {:stop, _} ->
            {:next, machine, {:loop_end, effect}}

          _ ->
            fail(:unsupported_loop_effect, [effect])
        end

      _ ->
        fail(:loop_ended_without_outcome, [])
    end
  end

  defp loop_step(handle, machine, event, read) do
    input = {held(machine, "loop", read), event}

    case Loop.step(handle, input, read) do
      {next, effects} when is_list(effects) ->
        rebuildable? = split_commit(effects) != nil
        held_updates = %{"loop" => next, "loop_in" => if(rebuildable?, do: input, else: nil)}

        {:next, machine |> hold(held_updates) |> Map.put("pending", effects), :drain}

      _ ->
        fail(:invalid_loop_step, [])
    end
  end

  defp fresh_loop(machine, after_name, event) do
    {:next, machine |> Map.put("after", after_name) |> hold(%{"loop" => nil}), {:loop, event}}
  end

  defp round_loop(machine, facts, event) do
    machine =
      machine
      |> Map.put("after", "round")
      |> Map.put("response", nil)
      |> Map.put("start", event)
      |> hold(%{"loop" => nil})

    emit_in(machine, "round_io", {:round, facts})
  end

  # -- Lost model calls --

  defp lost_events(handle, detail, snapshot, read) do
    sid = Session.get(handle, :session_id)
    if not is_binary(sid), do: fail(:badarg, [])

    nonce = AgentLoop.integer_value(observe_read(:nonce, read))
    now = div(now_ms(), 1000)
    event = %{"reason" => "llm_task_failed", "detail" => detail}
    started? = is_integer(snapshot) and snapshot > 0
    event = if started?, do: Map.put(event, "transcript_hwm", snapshot - 1), else: event

    events = [
      %{"type" => "status", "session_id" => sid, "status" => "idle"},
      %{
        "type" => "session_event",
        "event_id" => "llm-call-failed:#{sid}:#{nonce}",
        "kind" => "llm_call_failed",
        "source" => "internal_runtime",
        "event" => event,
        "created_at" => now
      }
    ]

    if not started? do
      events
    else
      ack =
        with_projected(handle, events, fn failed ->
          notified = Session.get(failed, :runtime_failure_reply)

          if is_map(notified) and is_binary(Map.get(notified, "notification_outcome")) and
               truthy?(ask(failed, :llm_failure_ack?, nil, read)) do
            [
              %{
                "type" => "ack",
                "session_id" => sid,
                "last_ack_message_id" => snapshot - 1,
                "keep_round_budget" => true
              }
            ]
          else
            []
          end
        end)

      events ++ ack
    end
  end

  defp after_lost(handle, machine, read) do
    snapshot = machine |> get("facts") |> get("id_snapshot")
    queued = get(machine, "queue_snapshot")
    next = Session.get(handle, :next_message_id)
    queue = Session.get(handle, :next_queue_id)

    transcript? = is_integer(snapshot) and is_integer(next) and next > snapshot
    arrived? = is_integer(queued) and is_integer(queue) and queue > queued

    if transcript? or arrived? or truthy?(ask(handle, :guard_disposition_pending?, nil, read)) do
      finish(:reprocess)
    else
      finish(:idle)
    end
  end

  # -- Handover --

  defp handover_step(handle, machine, read) do
    case ask(handle, :compaction_prepare, {get(machine, "mode"), get(machine, "facts")}, read) do
      {:done, result, events} ->
        if wrap(events) == [] do
          {:next, machine, {:compacted, {:ok, result}}}
        else
          archive? = get(result, "status") == "handed_over"

          machine =
            machine
            |> Map.put("result", result)
            |> Map.put("rebuild", :handover)

          emit_in(machine, "compaction_commit", {:commit, events, [], %{"archive" => archive?}})
        end

      other ->
        fail(:invalid_compaction_prepare, [other])
    end
  end

  # -- Rebuilt commits --

  defp rebuild(handle, machine, read) do
    case get(machine, "rebuild") do
      :loop ->
        case Loop.step(handle, held(machine, "loop_in", read), read) do
          {next, effects} when is_list(effects) ->
            machine = hold(machine, %{"loop" => next})

            case split_commit(effects) do
              {commit, post} -> emit_in(Map.put(machine, "pending", post), "loop_io", commit)
              nil -> {:next, Map.put(machine, "pending", effects), :drain}
            end

          _ ->
            fail(:invalid_loop_step, [])
        end

      :handover ->
        handover_step(handle, machine, read)

      :lost ->
        events =
          lost_events(
            handle,
            get(machine, "detail"),
            machine |> get("facts") |> get("id_snapshot"),
            read
          )

        emit_in(machine, "lost_commit", {:commit, events, [], %{"lost" => true}})

      other ->
        fail(:not_rebuildable, [other])
    end
  end

  # -- Activation and round helpers --

  defp settle(machine, outcome),
    do: emit_in(Map.put(machine, "outcome", outcome), "settle", :fence)

  defp activation_failure(machine, reason) do
    if get(machine, "entry_kind") == "full" do
      finish({:recovery_failure, :activation_read, reason})
    else
      finish({:activation_error, reason})
    end
  end

  defp config_facts(handle, config, snapshot, read) do
    config = put(config, "nonce", observe_read(:nonce, read))
    ask(handle, :round_facts, {config, snapshot, nil}, read)
  end

  defp abandon(machine, reason),
    do: emit_in(Map.put(machine, "reason", reason), "abandon", {:round_abandon, reason})

  defp round_failure(machine, reason) do
    if get(machine, "fail_as") == "compaction" do
      finish({:recovery_failure, :compaction, reason})
    else
      finish({:round_failure, reason})
    end
  end

  defp after_outcome(machine, outcome) do
    case outcome do
      :context_overflow -> {:next, machine, :compact_round}
      :async_tools_started -> finish(:idle)
      :guard_failure_parked -> finish(:idle)
      {:error, reason} -> round_failure(machine, reason)
      _ -> finish(:reprocess)
    end
  end

  defp after_compaction(handle, machine, read) do
    cont = get(machine, "cont")
    result = get(machine, "result")

    cond do
      cont == :reply ->
        finish(:idle)

      cont == :control ->
        if ok?(result),
          do: finish(:reprocess),
          else: finish({:recovery_failure, :compaction, error_reason(result)})

      not ok?(result) ->
        finish({:recovery_failure, :compaction, error_reason(result)})

      cont == :recover_overflow and truthy?(ask(handle, :context_overflow_pending?, nil, read)) ->
        reason =
          case result do
            {:ok, r} -> default(get(r, "reason"), "no compaction progress")
            _ -> "no compaction progress"
          end

        machine =
          machine
          |> Map.put("reason", reason)
          |> Map.put("fail_as", "compaction")

        emit_in(machine, "failure_config", {:round_prepare, :failure})

      true ->
        {:next, machine, {:round, :normal}}
    end
  end

  # -- Instructions --

  defp run(handle, machine, instr, read) do
    case instr do
      :process ->
        emit_in(Map.put(machine, "entry_kind", "full"), "recover", :recover)

      :repair ->
        case repair_events(handle, get(machine, "entry"), read) do
          {:ok, [], _} ->
            recovery = observe_recovery(handle, machine, read)

            emit_in(
              Map.put(machine, "recovery", recovery),
              "repaired",
              {:apply_recovery, recovery}
            )

          {:ok, events, _} ->
            emit_in(machine, "repair_commit", plain_commit(events))

          {:error, reason} ->
            finish({:recovery_failure, :repair_read, reason})

          other ->
            fail(:invalid_repair, [other])
        end

      :process_fast ->
        case repair_events(handle, get(machine, "entry"), read) do
          {:ok, [], _} ->
            {:next, Map.put(machine, "entry_kind", "fast"), :fast_activation}

          {:ok, _, _} ->
            {:next, machine, :process}

          {:error, reason} ->
            finish({:recovery_failure, :repair_read, reason})

          other ->
            fail(:invalid_repair, [other])
        end

      :prepare_activation ->
        if truthy?(ask(handle, :guard_disposition_pending?, nil, read)) and
             ask(handle, :materialize_pending_input_events, 100, read) == {[], false, 0} do
          {:next, machine, {:round, :guard}}
        else
          facts = ask(handle, :activation_facts, nil, read)
          fresh_loop(machine, "activation", {:activate, facts})
        end

      :fast_activation ->
        if truthy?(ask(handle, :guard_disposition_pending?, nil, read)) do
          {:next, machine, :fast_fallback}
        else
          emit_in(machine, "plan", {:plan, :fast})
        end

      :fast_fallback ->
        if get(machine, "entry_kind") == "fast" do
          {:next, machine, :process}
        else
          finish({:fast_end, :fallback})
        end

      {:loop, event} ->
        loop_step(handle, machine, event, read)

      :drain ->
        drain(machine)

      {:loop_end, outcome} ->
        handle_loop_end(machine, outcome)

      :rebuild ->
        rebuild(handle, machine, read)

      {:planned, {outcome, changed}} ->
        handle_planned(machine, outcome, changed)

      {:configured, config} ->
        plan =
          ask(handle, :activation_plan, {get(config, "prompt"), get(config, "compaction")}, read)

        machine = Map.put(machine, "args", get(plan, "args"))

        cond do
          truthy?(get(plan, "compact")) ->
            if get(machine, "entry_kind") != "full" do
              {:next, machine, :fast_fallback}
            else
              emit_in(machine, "fallback_fence", :fence)
            end

          truthy?(get(plan, "sequential")) ->
            emit_in(machine, "activate", {:command, :activate, get(plan, "args")})

          true ->
            emit_in(machine, "speculate", {:speculate, get(plan, "args")})
        end

      :fallback_activate ->
        emit_in(machine, "fallback_activate", {:command, :activate, {[], 0, nil, false}})

      {:round, :fresh} ->
        emit_in(machine, "refresh", :refresh)

      {:round, kind} ->
        kind =
          if kind in [:normal, :prepared] and
               truthy?(ask(handle, :guard_disposition_pending?, nil, read)) do
            :guard
          else
            kind
          end

        machine =
          machine
          |> Map.put("kind", kind)
          |> Map.put("fail_as", nil)
          |> Map.put("args", nil)

        emit_in(machine, "round_prepare", {:round_prepare, kind})

      {:prepared_round, config} ->
        if get(machine, "kind") == :guard do
          facts = config_facts(handle, config, nil, read)
          round_loop(machine, facts, {:guard_notice, facts})
        else
          case ask(handle, :round_request, config, read) do
            {:ok, request, facts} ->
              emit_in(
                Map.put(machine, "facts", facts),
                "call_model",
                {:call_model, request, facts}
              )

            {:guard_notice, _} ->
              abandon(machine, :guard_disposition_pending)

            {:error, reason} ->
              abandon(machine, reason)

            other ->
              fail(:invalid_round_request, [other])
          end
        end

      {:round_failed, reason} ->
        cond do
          get(machine, "kind") == :speculative ->
            machine =
              machine
              |> Map.put("kind", :prepared)
              |> Map.put("reason", reason)

            emit_in(machine, "retry_fence", :await_fence)

          get(reason, "error_class") == "billing_unavailable" and
              get(reason, "retryable") === false ->
            emit_in(
              Map.put(machine, "reason", reason),
              "billing_failure_config",
              {:round_prepare, :failure}
            )

          match?({:unstarted, _detail}, reason) ->
            {:unstarted, detail} = reason
            events = lost_events(handle, detail, nil, read)

            emit_in(
              Map.put(machine, "detail", detail),
              "unstarted_commit",
              plain_commit(events, %{"fresh" => true})
            )

          true ->
            round_failure(machine, reason)
        end

      :lost ->
        rebuild(handle, Map.put(machine, "rebuild", :lost), read)

      :compact_round ->
        recovery? = truthy?(ask(handle, :context_overflow_pending?, nil, read))
        cont = if recovery?, do: :recover_overflow, else: :run_round

        machine =
          machine
          |> Map.put("cont", cont)
          |> Map.put("mode", :maybe_compact)
          |> Map.put("recovery", recovery?)

        emit_in(machine, "compaction_facts", {:compaction_facts, :maybe_compact})

      {:compaction_prepare, facts} ->
        handover_step(handle, Map.put(machine, "facts", facts), read)

      {:compacted, result} ->
        emit_in(
          Map.put(machine, "result", result),
          "compacted",
          {:compacted, result, get(machine, "cont")}
        )

      :after_compaction ->
        after_compaction(handle, machine, read)

      _ ->
        fail(:invalid_instruction, [instr])
    end
  end

  defp handle_loop_end(machine, outcome) do
    after_name = get(machine, "after")

    if after_name == "return" do
      finish({:loop_end, outcome})
    else
      case outcome do
        {:materialize, mode} ->
          emit_in(machine, "plan", {:plan, mode})

        {:stop, result} ->
          if after_name == "round" do
            emit_in(
              Map.put(machine, "outcome", result),
              "round_outcome",
              {:round_outcome, result}
            )
          else
            case result do
              r when r in [:idle, :wait] ->
                emit_in(Map.put(machine, "outcome", r), "settle", :fence)

              {:error, reason} ->
                activation_failure(machine, reason)

              _ ->
                fail(:invalid_loop_outcome, [result])
            end
          end

        _ ->
          fail(:invalid_loop_outcome, [outcome])
      end
    end
  end

  defp handle_planned(machine, outcome, changed) do
    machine = Map.put(machine, "changed", changed)

    case outcome do
      :run ->
        emit_in(machine, "round_config", :round_config)

      :wait ->
        settle(machine, outcome)

      :fallback ->
        {:next, machine, :fast_fallback}

      o when o in [:idle, :continue] ->
        if get(machine, "entry_kind") == "full" do
          settle(machine, o)
        else
          finish({:fast_end, o})
        end

      _ ->
        fail(:invalid_plan_outcome, [outcome])
    end
  end

  # -- Resume on host event --

  defp resume(handle, machine, event, read) do
    phase = get(machine, "phase")

    case event do
      {:process, entry} ->
        {:next, Map.put(machine, "entry", entry), :process}

      {:process_fast, entry} ->
        {:next, Map.put(machine, "entry", entry), :process_fast}

      :activate_fast ->
        {:next, machine |> Map.put("entry", %{}) |> Map.put("entry_kind", "admission"),
         :fast_activation}

      {:round_run, kind} ->
        {:next, Map.put(machine, "entry_kind", "round"), {:round, kind}}

      {:compact, mode, facts, cont} ->
        machine =
          machine
          |> Map.put("mode", mode)
          |> Map.put("cont", cont)
          |> Map.put("recovery", false)

        {:next, machine, {:compaction_prepare, facts}}

      {:loop, loop_machine, loop_event} ->
        {:next, machine |> Map.put("after", "return") |> hold(%{"loop" => loop_machine}),
         {:loop, loop_event}}

      :rebuild ->
        if phase in ["loop_io", "compaction_commit", "lost_commit"] do
          {:next, machine, :rebuild}
        else
          fail(:unexpected_event, [phase, event])
        end

      {:done, value} ->
        resume_done(handle, machine, phase, value, read)

      {:model, response} ->
        if phase == "model" do
          emit_in(
            Map.put(machine, "response", response),
            "response_router",
            {:fact, :canonical_router}
          )
        else
          fail(:unexpected_event, [phase, event])
        end

      {:model_lost, facts} ->
        if phase == "model" do
          machine =
            machine
            |> Map.put("detail", get(facts, "detail"))
            |> Map.put("queue_snapshot", get(facts, "queue_snapshot"))

          {:next, machine, :lost}
        else
          fail(:unexpected_event, [phase, event])
        end

      _ ->
        fail(:unexpected_event, [phase, event])
    end
  end

  defp resume_done(handle, machine, phase, value, read) do
    case phase do
      "recover" ->
        if continues?(value),
          do: {:next, machine, :repair},
          else: finish({:apply_recovery, value})

      "repair_commit" ->
        if ok?(value) do
          recovery = observe_recovery(handle, machine, read)
          emit_in(Map.put(machine, "recovery", recovery), "repaired", {:apply_recovery, recovery})
        else
          finish({:recovery_failure, :repair_commit, error_reason(value)})
        end

      "repaired" ->
        if continues?(get(machine, "recovery")),
          do: {:next, machine, :prepare_activation},
          else: finish(:idle)

      "loop_io" ->
        cond do
          value == :ok ->
            {:next, machine, :drain}

          get(machine, "after") == "activation" ->
            activation_failure(machine, materialization_error(error_reason(value)))

          true ->
            round_failure(machine, error_reason(value))
        end

      "loop_answer" ->
        {:next, machine, {:loop, {:fact, value}}}

      "loop_data" ->
        case value do
          {:error, reason} -> round_failure(machine, reason)
          _ -> {:next, machine, {:loop, value}}
        end

      "round_io" ->
        case value do
          {:error, reason} -> round_failure(machine, reason)
          _ -> {:next, Map.put(machine, "start", nil), {:loop, get(machine, "start")}}
        end

      "refresh" ->
        if ok?(value) do
          {:next, machine, {:round, :normal}}
        else
          {:next, Map.put(machine, "kind", :fresh), {:round_failed, error_reason(value)}}
        end

      "abandon" ->
        {:next, machine, {:round_failed, get(machine, "reason")}}

      "plan" ->
        {:next, machine, {:planned, value}}

      "settle" ->
        if ok?(value) do
          if get(machine, "outcome") == :continue, do: finish(:reprocess), else: finish(:idle)
        else
          activation_failure(machine, materialization_error(error_reason(value)))
        end

      "round_config" ->
        case value do
          {:ok, config} -> {:next, machine, {:configured, config}}
          _ -> activation_failure(machine, error_reason(value))
        end

      "fallback_fence" ->
        if ok?(value),
          do: {:next, machine, :fallback_activate},
          else: activation_failure(machine, materialization_error(error_reason(value)))

      "fallback_activate" ->
        if ok?(value),
          do: {:next, machine, :compact_round},
          else: activation_failure(machine, error_reason(value))

      "activate" ->
        if ok?(value),
          do: {:next, machine, {:round, :prepared}},
          else: activation_failure(machine, error_reason(value))

      "speculate" ->
        case value do
          :started ->
            {:next, machine, {:round, :speculative}}

          :sequential ->
            emit_in(machine, "activate", {:command, :activate, get(machine, "args")})

          _ ->
            activation_failure(machine, error_reason(value))
        end

      "retry_fence" ->
        if ok?(value) do
          reason = get(machine, "reason")

          if get(reason, "error_class") == "billing_unavailable" and
               get(reason, "retryable") === false do
            {:next, machine, {:round_failed, reason}}
          else
            {:next, machine, {:round, :prepared}}
          end
        else
          activation_failure(machine, error_reason(value))
        end

      "gate_fence" ->
        if ok?(value),
          do: {:emit, Map.put(machine, "phase", "model"), :await},
          else: activation_failure(machine, error_reason(value))

      "round_prepare" ->
        case value do
          {:ok, config} -> {:next, machine, {:prepared_round, config}}
          _ -> {:next, machine, {:round_failed, error_reason(value)}}
        end

      "billing_failure_config" ->
        case value do
          {:ok, config} ->
            facts = config_facts(handle, config, :current, read)
            round_loop(machine, facts, {:model_failure, get(machine, "reason"), facts})

          _ ->
            round_failure(machine, error_reason(value))
        end

      "failure_config" ->
        case value do
          {:ok, config} ->
            facts = config_facts(handle, config, :current, read)
            failure = ask(handle, :context_overflow_failure, get(machine, "reason"), read)
            round_loop(machine, facts, {:model_failure, failure, facts})

          _ ->
            finish({:recovery_failure, :compaction, error_reason(value)})
        end

      "call_model" ->
        if value == :started do
          if get(machine, "kind") == :speculative do
            emit_in(machine, "gate_fence", :await_fence)
          else
            {:emit, Map.put(machine, "phase", "model"), :await}
          end
        else
          {:next, machine, {:round_failed, error_reason(value)}}
        end

      "round_outcome" ->
        after_outcome(machine, get(machine, "outcome"))

      "lost_commit" ->
        emit_in(machine, "lost_report", {:call_failed, ok?(value)})

      "lost_report" ->
        after_lost(handle, machine, read)

      "unstarted_commit" ->
        emit_in(machine, "unstarted_report", {:call_failed, ok?(value)})

      "unstarted_report" ->
        finish(:idle)

      "response_router" ->
        facts = put(get(machine, "facts"), "canonical_router", value)
        round_loop(machine, facts, {:model_response, get(machine, "response"), facts})

      "compaction_facts" ->
        facts = put(value, "overflow_recovery", get(machine, "recovery"))
        {:next, machine, {:compaction_prepare, facts}}

      "compaction_commit" ->
        if ok?(value) do
          {:next, machine, {:compacted, {:ok, get(machine, "result")}}}
        else
          {:next, machine, {:compacted, {:error, error_reason(value)}}}
        end

      "compacted" ->
        {:next, machine, :after_compaction}

      _ ->
        fail(:unexpected_event, [phase, {:done, value}])
    end
  end

  # -- Helpers --

  defp ask(handle, name, args, read) when is_function(read, 1),
    do: Session.query(handle, name, args, read)

  defp ask(handle, name, args, _read),
    do: Session.query(handle, name, args)

  defp observe_read(request, read) when is_function(read, 1), do: read.(request)

  defp observe_read(request, _read),
    do: raise(ArgumentError, "unanswered session read: #{inspect(request)}")

  defp with_projected(handle, [], fun), do: fun.(handle)

  defp with_projected(handle, events, fun) do
    projected = Session.apply_batch(handle, events)

    try do
      fun.(projected)
    after
      Session.release(projected)
    end
  end

  defp emit_in(machine, phase, effect),
    do: {:emit, Map.put(machine, "phase", phase), effect}

  defp finish(effect), do: {:emit, @idle_machine, effect}

  defp ok?(:ok), do: true

  defp ok?(tuple) when is_tuple(tuple) and tuple_size(tuple) >= 1 and elem(tuple, 0) == :ok,
    do: true

  defp ok?(_), do: false

  defp error_reason({:error, reason}), do: reason
  defp error_reason(other), do: other

  defp plain_commit(events, mode \\ %{}) do
    {:commit, events, [], Map.put(mode, "rebuild", false)}
  end

  defp materialization_error(reason),
    do: {:visible_reply_pre_llm_error, :activation_materialization, reason}

  defp get(map, k) when is_map(map), do: Map.get(map, k)
  defp get(_map, _k), do: nil

  defp map_get(map, k) when is_map(map), do: Map.get(map, k)
  defp map_get(_map, _k), do: nil

  defp put(map, k, v) when is_map(map), do: Map.put(map, k, v)
  defp put(other, _k, _v), do: other

  defp default(value, fallback) when value in [nil, false], do: fallback
  defp default(value, _fallback), do: value

  defp truthy?(value), do: value != nil and value != false

  defp wrap(list) when is_list(list), do: list
  defp wrap(nil), do: []
  defp wrap(value), do: [value]

  defp as_list!(list) when is_list(list), do: list
  defp as_list!(value), do: fail(:badarg, [value])

  defp now_ms, do: Session.now_ms()

  defp fail(tag, args), do: Session.raise_kernel({tag, args})
end
