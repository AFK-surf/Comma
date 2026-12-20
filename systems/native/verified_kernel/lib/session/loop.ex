defmodule SalixVerifiedKernel.Session.Loop do
  @moduledoc """
  The agent loop (`loop_step`) in pure Elixir.

  `step(handle, {machine, event})` returns `{next_machine, effects}` using
  resident Session queries and fields. The host executes effects and answers
  with the next event.
  """

  alias SalixVerifiedKernel.{AgentLoop, Session}
  alias SalixVerifiedKernel.AgentLoop.TerminalReply
  alias SalixVerifiedKernel.Session.Data

  @host_forbidden ["queue_ack", "queue_consume", "archive_advance", "session_stamp"]

  @failure_summary "I couldn't complete this request. I have stopped this execution. Any external action without a confirmed result may still need cleanup."

  @model_summary "The model service could not continue this request. Ask your workspace administrator to check model availability, access and usage limits. Work already started may still finish. This notice does not cancel it or confirm its result."

  @settled_kinds [
    "terminal_reply_delivered",
    "channel_onboarding_settled",
    "runtime_failure_reply_settled"
  ]

  @doc false
  def step(handle, args, read \\ nil)

  def step(handle, {machine, event}, read) do
    sid = Session.get(handle, :session_id)

    case event do
      {:model_response, response, round} ->
        machine = %{"round" => round, "response" => response}

        stale? =
          truthy?(
            ask(handle, :response_stale?, {key(round, "id_snapshot"), key(round, "guard")}, read)
          )

        if stale? do
          {put_phase(machine, "boundary"),
           [
             notify(:steered, kind_of(response)),
             notify(:meter, "stale"),
             notify(:draft, :cancel),
             :continue
           ]}
        else
          {put_phase(machine, "classify"), [notify(:meter, "ok"), :continue]}
        end

      {:guard_notice, round} ->
        machine =
          %{"round" => put(round, "entry", "guard_notice")}
          |> put_phase("guard_notice")

        guard_notice(handle, machine, read)

      {:model_failure, info, round} ->
        machine = %{"round" => round} |> put_phase("classify")
        model_failure(handle, machine, info, false, read)

      {:commit_results, pending, results, round} ->
        machine =
          %{"round" => round}
          |> put_phase("results_only")
          |> Map.put("pending", pending)
          |> Map.put("results", results)

        {machine, [{:store_results, pending, results}]}

      {:record, record} ->
        current = key(machine, "phase")

        cond do
          current == "final_record" -> final_record(handle, machine, record, read)
          current == "intent" -> intent_record(handle, machine, record)
          true -> fail(:loop_order, [current])
        end

      {:tools_done, results, async} ->
        current = key(machine, "phase")

        cond do
          current == "tools" ->
            tools_done(handle, machine, results, async, read)

          current == "notice_results" ->
            next =
              machine
              |> Map.put("results", results)
              |> Map.put("async", async)

            {next, [{:store_results, key(machine, "pending"), results}]}

          true ->
            fail(:loop_order, [current])
        end

      {:results_stored, events, hwm, base, stored} ->
        current = key(machine, "phase")

        if current in ["results", "results_only", "notice_results"] do
          results_stored(handle, machine, events, hwm, base, stored, read)
        else
          fail(:loop_order, [current])
        end

      {:activate, facts} ->
        activation(handle, %{"round" => facts, "entry" => "activation"}, read)

      {:wait_timeout, wait_id, source, facts} ->
        timeout_entry(
          handle,
          %{
            "round" => facts,
            "entry" => "wait_timeout",
            "wait_id" => wait_id,
            "source" => source
          },
          read
        )

      {:fact, value} ->
        current = key(machine, "phase")

        if current == "busy" do
          expire(handle, machine, value)
        else
          fail(:loop_order, [current])
        end

      :continue ->
        continue_step(handle, sid, machine, read)

      _ ->
        fail(:function_clause, [])
    end
  end

  def step(_handle, _args, _read), do: fail(:function_clause, [])

  defp continue_step(handle, sid, machine, read) do
    current = key(machine, "phase")

    case current do
      "classify" ->
        classify(handle, machine, read)

      "activation" ->
        activation(handle, machine, read)

      "timeout" ->
        timeout_entry(handle, machine, read)

      "boundary" ->
        {put_phase(machine, "done"),
         [commit([status_event(sid, "idle")]), {:stop, :round_boundary}]}

      "output_committed" ->
        output_committed(handle, machine, read)

      "model_failed" ->
        model_failed(handle, machine, read)

      "guard_notice" ->
        guard_notice(handle, machine, read)

      "notice_cleanup" ->
        notice_cleanup(handle, machine, read)

      "notice_committed" ->
        if truthy?(key(machine, "async")) do
          {put_phase(machine, "done"),
           [notify(:observations, key(machine, "results")), {:stop, :async_tools_started}]}
        else
          {stopped, stop_effects} = final_stop(machine)
          {stopped, [notify(:observations, key(machine, "results")) | stop_effects]}
        end

      "guard_outcome" ->
        guard_outcome(handle, machine, read)

      "continuation" ->
        continuation(handle, machine, read)

      "async_boundary" ->
        {put_phase(machine, "done"),
         [commit([status_event(sid, "idle")]), {:stop, :async_tools_started}]}

      "boundary_after_tools" ->
        {put_phase(machine, "done"),
         [
           commit([status_event(sid, "idle")]),
           notify(:telemetry, :boundary),
           {:stop, :round_boundary}
         ]}

      _ ->
        fail(:loop_order, [current])
    end
  end

  # -- Guard parking and runtime failure notices --

  defp final_stop(machine) do
    if fact(machine, "entry") == "guard_notice" do
      {put_phase(machine, "guard_outcome"), [:continue]}
    else
      {put_phase(machine, "done"), [{:stop, :final}]}
    end
  end

  defp guard_outcome(handle, machine, read) do
    settled? =
      is_map(Session.get(handle, :runtime_failure_reply)) or
        not truthy?(ask(handle, :guard_disposition_pending?, nil, read))

    {put_phase(machine, "done"), [{:stop, if(settled?, do: :final, else: :guard_failure_parked)}]}
  end

  defp park(handle, machine, read) do
    {guard, detail} =
      cond do
        truthy?(ask(handle, :runaway_unsettled_rounds_exhausted?, nil, read)) ->
          {"runaway_guard_parked", ask(handle, :consecutive_unsettled_rounds, nil, read)}

        truthy?(ask(handle, :repeated_tool_results_exhausted?, nil, read)) ->
          {"repeated_tool_result_parked",
           {ask(handle, :consecutive_repeated_tool_results, nil, read),
            ask(handle, :repeated_tool_result_tool, nil, read)}}

        true ->
          {"input_round_budget_parked", ask(handle, :rounds_since_fresh_input, nil, read)}
      end

    {put_phase(machine, "guard_notice"),
     [
       notify(:guard_parked, {guard, detail}),
       notify(:report, guard),
       notify(:activity, :llm_failed),
       notify(:activity, :idle),
       :continue
     ]}
  end

  defp guard_notice(handle, machine, read) do
    {stopped, stop_effects} = final_stop(machine)
    settle = ask(handle, :guard_failure_local_settlement, nil, read)

    cond do
      is_list(settle) ->
        {stopped, [commit(settle) | stop_effects]}

      is_map(Session.get(handle, :runtime_failure_reply)) ->
        {stopped, stop_effects}

      not truthy?(fact(machine, "guard_config")) ->
        {stopped, stop_effects}

      true ->
        sid = Session.get(handle, :session_id)
        aid = Session.get(handle, :next_message_id)
        reserved = ask(handle, :guard_failure_prepare, aid, read)

        if not is_map(reserved) do
          {stopped, stop_effects}
        else
          attempt = key(reserved, "attempt")
          calls = attempt |> key("notices") |> wrap() |> Enum.map(&notice_call(attempt, &1))

          authorized? =
            fact(machine, "role") == "router" and truthy?(fact(machine, "canonical_router"))

          machine =
            machine
            |> Map.put("notice", calls)
            |> Map.put("notice_aid", aid)
            |> Map.put("notice_authorized", authorized?)

          {put_phase(machine, "notice_cleanup"),
           [
             commit([notice_record(sid, aid, attempt) | wrap(key(reserved, "events"))], aid),
             :continue
           ]}
        end
    end
  end

  defp notice_cleanup(handle, machine, read) do
    events = ask(handle, :guard_failure_cleanup_events, {nil, now_ms()}, read)

    if events == nil do
      {machine, [{:stop, {:error, :guard_failure_foreign_running_work}}]}
    else
      calls = key(machine, "notice")

      pending = %{
        "calls" => calls,
        "aid" => key(machine, "notice_aid"),
        "track" => false,
        "checkpoint" => nil
      }

      machine =
        machine
        |> put_phase("notice_results")
        |> Map.put("pending", pending)

      cleanup_events = as_list!(events)
      cleanup = if cleanup_events == [], do: [], else: [commit(cleanup_events)]

      if truthy?(key(machine, "notice_authorized")) do
        {machine,
         cleanup ++
           [
             {:run_tools, calls,
              %{"mode" => "runtime_failure_notice", "aid" => key(machine, "notice_aid")}}
           ]}
      else
        refusals =
          calls
          |> wrap()
          |> Enum.map(fn call ->
            %{
              id: key(call, "id"),
              name: key(key(call, "args"), "tool"),
              status: "guidance",
              error: true,
              content:
                "Runtime failure notification was refused: this session has no send authority.",
              runtime_failure_reply: key(call, "runtime_failure_reply")
            }
          end)

        machine =
          machine
          |> Map.put("results", refusals)
          |> Map.put("async", false)

        {machine, cleanup ++ [{:store_results, pending, refusals}]}
      end
    end
  end

  defp notice_text(binding) do
    case key(binding, "billing_reason") do
      "insufficient_credits" ->
        "I stopped because this workspace is out of Comma credits. Add credits in Settings > Usage & billing, then send your message again."

      "provider_quota_exhausted" ->
        "I stopped because the model provider account behind your own API key or subscription has run out, and Comma credits do not cover it. Add funds with that provider or wait for its limit to reset (Settings > Model & API shows which account this assistant uses), then send your message again."

      "quota_exhausted" ->
        "I stopped because your own subscription that serves this assistant's model has reached its usage limit. It resets on its own: send your message again after that, or choose another model in Settings > Model & API now."

      "model_unavailable" ->
        "I stopped because the model chosen for this assistant cannot be used right now. Choose another model in Settings > Model & API, or enable an account there that serves this one (when only an API key serves it, also turn on Allow pay-per-use), then send your message again."

      reason when reason in ["account_inactive", "missing_account"] ->
        "Billing is unavailable for this request. Ask your workspace administrator to check the billing account, then try again."

      _ ->
        if key(binding, "failure_reason") == "model", do: @model_summary, else: @failure_summary
    end
  end

  defp notice_call(attempt, notice) do
    model? = key(attempt, "failure_reason") == "model"
    summary = notice_text(attempt)
    target = key(notice, "reply_target")
    tool = key(target, "tool")
    params = key(target, "params")

    params =
      if tool == "im_api.internal.send_message" do
        put(params, "content", [%{"type" => "text", "text" => summary}])
      else
        put(params, "text", summary)
      end

    intent =
      if model? do
        %{"reply_mode" => "progress"}
      else
        %{"reply_mode" => "final", "final_outcome" => "blocked"}
      end

    %{
      "id" => key(notice, "tool_call_id"),
      "name" => "call",
      "args" =>
        Map.merge(
          %{"tool" => tool, "params" => params},
          intent
        ),
      "runtime_failure_reply" => attempt,
      "obligation_key" => key(notice, "key")
    }
  end

  defp notice_record(sid, aid, attempt) do
    count = attempt |> key("notices") |> wrap() |> length()

    %{
      "type" => "runtime_message",
      "session_id" => sid,
      "from_queue" => true,
      "message_id" => aid,
      "runtime_message_id" => key(attempt, "tool_call_id"),
      "runtime_message_type" => "runtime_failure_reply",
      "dedupe_key" => key(attempt, "tool_call_id"),
      "summary" =>
        "Runtime failure notice for each of the #{count} people waiting in this activation: " <>
          notice_text(attempt),
      "no_wake" => true
    }
  end

  # -- Final output --

  defp finish_terminal(terminal) when not is_map(terminal), do: false

  defp finish_terminal(terminal) do
    cond do
      key(terminal, "no_reply") === true ->
        case key(terminal, "declined") do
          [_ | _] = ids -> {:silent, ids}
          _ -> :silent
        end

      key(terminal, "outcome") == "blocked" ->
        :blocked

      true ->
        true
    end
  end

  defp finalize(handle, machine, terminal, read) do
    prep =
      ask(
        handle,
        :output_preparation,
        {fact(machine, "vphase"), key(terminal, "outcome"), key(terminal, "no_reply") === true,
         key(terminal, "declined")},
        read
      )

    case prep do
      {terminal_result, _} ->
        machine =
          machine
          |> put_phase("final_record")
          |> Map.put("terminal", terminal)

        {machine,
         [
           {:build_record,
            record_spec(machine, "final", %{
              "terminal_call" => key(terminal, "call"),
              "terminal_result" => terminal_result
            })}
         ]}

      _ ->
        fail(:function_clause, [])
    end
  end

  defp final_record(handle, machine, record, read) do
    if not fresh?(handle, record) do
      finalize(handle, machine, key(machine, "terminal"), read)
    else
      admit_host_events!(wrap(key(record, "leading")) ++ [key(record, "assistant")])
      terminal = key(machine, "terminal")
      vphase = fact(machine, "vphase")

      preparation =
        case ask(
               handle,
               :output_preparation,
               {vphase, key(terminal, "outcome"), key(terminal, "no_reply") === true,
                key(terminal, "declined")},
               read
             ) do
          {_, prep} -> prep
          _ -> fail(:function_clause, [])
        end

      aid = key(record, "aid")
      sid = Session.get(handle, :session_id)
      unsettled = runaway_unsettled(sid, aid, key(machine, "content"), fact(machine, "nonce"))

      {events, opts, plan} =
        case ask(
               handle,
               :finish_output,
               {key(record, "leading"), key(record, "assistant"), aid, vphase,
                finish_terminal(terminal), unsettled},
               read
             ) do
          {_, events, opts, plan} -> {events, opts, plan}
          _ -> fail(:function_clause, [])
        end

      onboarding =
        if truthy?(map_get(plan, :onboarding?)) do
          ask(
            handle,
            :onboarding_settlement,
            {[], events,
             truthy?(ask(handle, :onboarding_authority_required?, nil, read)) and
               truthy?(fact(machine, "canonical_router"))},
            read
          )
        end

      committed = if is_list(onboarding), do: onboarding, else: events

      hwm =
        case opts do
          [{_, h}] -> h
          _ -> aid
        end

      pre = if :draft_clear in wrap(preparation), do: [notify(:draft, :cancel)], else: []

      machine =
        machine
        |> put_phase("output_committed")
        |> Map.put("output", {plan, is_list(onboarding)})

      {machine, pre ++ [commit(as_list!(committed), hwm), :continue]}
    end
  end

  defp output_committed(handle, machine, read) do
    {outcome, effects} =
      case ask(handle, :output_committed, key(machine, "output"), read) do
        {outcome, effects} -> {outcome, effects}
        _ -> fail(:function_clause, [])
      end

    reports =
      effects
      |> wrap()
      |> Enum.map(fn
        {:report, status} -> notify(:report, status)
        {:activity, activity} -> notify(:activity, activity)
        other -> notify(:effect, other)
      end)

    cond do
      outcome == :completed ->
        {put_phase(machine, "done"),
         reports ++
           [
             notify(:telemetry, :finalize),
             notify(:report, "completed"),
             notify(:activity, :idle),
             {:stop, :final}
           ]}

      outcome == :park ->
        {next, parked} = park(handle, machine, read)
        {next, reports ++ wrap(parked)}

      outcome == :dispose ->
        {put_phase(machine, "guard_notice"), reports ++ [notify(:activity, :idle), :continue]}

      true ->
        {put_phase(machine, "done"), reports ++ [{:stop, outcome}]}
    end
  end

  # -- Model failure and context overflow --

  defp model_failure(handle, machine, info, recover?, read) do
    sid = Session.get(handle, :session_id)
    hwm = ack_hwm(machine)
    overflow? = key(info, "category") == "context_overflow"
    recovery = Session.get(handle, :context_overflow_recovery)
    attempted? = is_map(recovery) and Map.get(recovery, "transcript_hwm") == hwm

    if recover? and overflow? and not attempted? do
      event = %{
        "type" => "session_event",
        "event_id" => "context-overflow:#{text(sid)}:#{text(hwm)}",
        "kind" => "context_overflow_recovery_requested",
        "source" => "internal_runtime",
        "created_at" => seconds(),
        "event" => %{
          "transcript_hwm" => hwm,
          "summary_sequence" => Session.get(handle, :summary_sequence),
          "compacted_through" => Session.get(handle, :compacted_through)
        }
      }

      {put_phase(machine, "done"),
       [
         notify(:draft, :cancel),
         commit([event, status_event(sid, "idle")]),
         {:stop, :context_overflow}
       ]}
    else
      info = ask(handle, :llm_retry_metadata, {info, hwm}, read)

      failed = %{
        "type" => "session_event",
        "event_id" => "llm-call-failed:#{text(sid)}:#{text(fact(machine, "nonce"))}",
        "kind" => "llm_call_failed",
        "source" => "internal_runtime",
        "event" => put(info, "transcript_hwm", hwm),
        "created_at" => seconds()
      }

      events = [failed, status_event(sid, "idle")]

      ack =
        if with_projected(handle, events, fn projected ->
             truthy?(ask(projected, :llm_failure_ack?, nil, read))
           end) do
          [
            %{
              "type" => "ack",
              "session_id" => sid,
              "last_ack_message_id" => hwm,
              "keep_round_budget" => true
            }
          ]
        else
          []
        end

      machine =
        machine
        |> put_phase("model_failed")
        |> Map.put("failure", info)

      {machine,
       [
         notify(:draft, :cancel),
         commit(events ++ ack, if(hwm > 0, do: hwm, else: nil)),
         :continue
       ]}
    end
  end

  defp model_failed(handle, machine, read) do
    parked =
      if truthy?(ask(handle, :llm_failures_exhausted?, nil, read)) do
        [
          notify(
            :llm_parked,
            {ask(handle, :consecutive_llm_failures, nil, read), key(machine, "failure")}
          )
        ]
      else
        []
      end

    {put_phase(machine, "done"),
     [
       notify(:report, "llm_failed"),
       notify(:activity, :llm_failed),
       notify(:activity, :idle)
     ] ++ parked ++ [{:stop, :final}]}
  end

  # -- Tool turn --

  defp tool_turn(machine, outcome) do
    machine =
      machine
      |> put_phase("intent")
      |> Map.put("decision_outcome", outcome)

    {machine,
     [
       notify(:draft, {:cancel_unless_source_send, key(machine, "calls")}),
       {:build_record,
        record_spec(machine, "tools", %{
          "decision_outcome" => outcome,
          "record_calls" => key(machine, "record_calls")
        })}
     ]}
  end

  defp intent_record(handle, machine, record) do
    if not fresh?(handle, record) do
      tool_turn(machine, key(machine, "decision_outcome"))
    else
      aid = key(record, "aid")
      admission = key(record, "admission")
      planned? = is_map(admission)

      events =
        wrap(key(record, "intent")) ++ if(planned?, do: wrap(key(admission, "events")), else: [])

      admit_host_events!(events)

      machine =
        machine
        |> advance_round!(:start, :commit_intent)
        |> advance_round!(:committed, :execute_tools)

      hwm = if planned?, do: key(admission, "hwm"), else: aid
      calls = key(machine, "calls")

      mode = %{
        "speculative" => truthy?(key(record, "speculative")),
        "cancel_draft_on_error" => true
      }

      progress =
        runaway_reset(Session.get(handle, :session_id), aid, calls, fact(machine, "nonce"))

      machine =
        machine
        |> put_phase("tools")
        |> Map.put("aid", aid)
        |> Map.put("planned", planned?)
        |> Map.put("progress_event", progress)

      {machine,
       [
         commit(events, hwm, mode),
         notify(:telemetry, :response_commit),
         notify(:activity, {:tool_calls_started, calls}),
         {:run_tools, calls,
          %{
            "mode" => "model_turn",
            "planned" => planned?,
            "aid" => aid,
            "progress_event" => progress
          }}
       ]}
    end
  end

  defp tools_done(handle, machine, results, async, read) do
    machine = advance_round!(machine, :executed, :commit_results)
    checkpoint = ask(handle, :tool_batch_checkpoint, results, read)

    pending = %{
      "calls" => key(machine, "calls"),
      "aid" => key(machine, "aid"),
      "track" => true,
      "checkpoint" => checkpoint,
      "planned" => key(machine, "planned"),
      "progress_event" => key(machine, "progress_event")
    }

    machine =
      machine
      |> put_phase("results")
      |> Map.put("pending", pending)
      |> Map.put("results", results)
      |> Map.put("async", async)

    if truthy?(key(machine, "planned")) do
      {put_phase(machine, "continuation"), [{:commit_planned_results, pending, results}]}
    else
      {machine, [{:store_results, pending, results}]}
    end
  end

  defp results_stored(handle, machine, events, hwm, base, stored, read) do
    if base != Session.get(handle, :next_message_id) do
      {machine, [{:store_results, key(machine, "pending"), key(machine, "results")}]}
    else
      admit_host_events!(wrap(events))
      pending = key(machine, "pending")
      sid = Session.get(handle, :session_id)
      aid = key(pending, "aid")
      nonce = fact(machine, "nonce")

      settled =
        ask(
          handle,
          :settle_tool_batch,
          {events, stored, key(pending, "track"), runaway_unsettled(sid, aid, "", nonce),
           runaway_reset(sid, aid, key(pending, "calls"), nonce),
           truthy?(ask(handle, :onboarding_authority_required?, nil, read)) and
             truthy?(fact(machine, "canonical_router"))},
          read
        )

      committed = as_list!(settled)

      if key(machine, "phase") == "results_only" do
        {put_phase(machine, "done"), [commit(committed, hwm), {:stop, :committed}]}
      else
        next_phase =
          if key(machine, "phase") == "notice_results",
            do: "notice_committed",
            else: "continuation"

        machine =
          machine
          |> put_phase(next_phase)
          |> Map.put("settled", settled?(committed))

        {machine, [commit(committed, hwm), :continue]}
      end
    end
  end

  defp wait_set?(results) do
    results
    |> wrap()
    |> Enum.any?(fn r ->
      events =
        if is_map(r) and Map.has_key?(r, :events) do
          Map.get(r, :events)
        else
          key(r, "events")
        end

      events
      |> wrap()
      |> Enum.any?(fn e ->
        key(e, "type") == "wait_set" or map_get(e, :type) == "wait_set"
      end)
    end)
  end

  defp continuation(handle, machine, read) do
    pending = key(machine, "pending")
    results = key(machine, "results")
    async? = truthy?(key(machine, "async"))

    parked? =
      ((truthy?(key(pending, "track")) and
          truthy?(ask(handle, :runaway_unsettled_rounds_exhausted?, nil, read))) or
         truthy?(ask(handle, :repeated_tool_results_exhausted?, nil, read)) or
         truthy?(ask(handle, :input_round_budget_exhausted?, nil, read))) and
        not truthy?(key(pending, "planned"))

    settled? = truthy?(key(machine, "settled")) and not truthy?(key(pending, "planned"))

    committed_notices =
      if(async?, do: [], else: [notify(:draft, :cancel)]) ++
        [notify(:observations, results), notify(:telemetry, :tool_commit)]

    machine = advance_round!(machine, :committed, :continue)

    decision =
      ask(
        handle,
        :tool_continuation,
        {parked?, settled?, async?, wait_set?(results), results, key(pending, "checkpoint")},
        read
      )

    done = put_phase(machine, "done")

    cond do
      decision == :park ->
        {next, park_effects} = park(handle, machine, read)
        {next, committed_notices ++ wrap(park_effects)}

      decision in [:terminal_reply, :contained_failure] ->
        {done, committed_notices ++ [notify(:activity, :idle_unscoped), {:stop, :final}]}

      decision == :repair_exhausted ->
        {done,
         committed_notices ++
           [notify(:activity, :llm_failed), notify(:activity, :idle), {:stop, :final}]}

      decision == :async_pause ->
        if wait_set?(results) do
          {done, committed_notices ++ [{:stop, :async_tools_started}]}
        else
          {put_phase(machine, "async_boundary"), committed_notices ++ [:continue]}
        end

      decision == :wait ->
        {done, committed_notices ++ [{:stop, :final}]}

      true ->
        {put_phase(machine, "boundary_after_tools"), committed_notices ++ [:continue]}
    end
  end

  # -- Activation --

  defp expire(handle, machine, busy) do
    wait = Session.get(handle, :wait)
    timer? = key(machine, "entry") == "wait_timeout"
    entry = put_phase(machine, if(timer?, do: "timeout", else: "activation"))

    if wait != key(machine, "expected") do
      {entry, [:continue]}
    else
      case AgentLoop.decide_wait_extension(wait, busy, now_ms(), fact(machine, "ceiling_ms")) do
        {:extend, next} ->
          event = wait_set_event(handle, next)

          if timer? do
            {put_phase(machine, "done"),
             [commit([event]), notify(:wait_extended, {next, "timer"}), {:stop, :ignored}]}
          else
            {entry, [commit([event]), notify(:wait_extended, {next, "recovery"}), :continue]}
          end

        _ ->
          if timer? do
            {put_phase(machine, "done"),
             [commit([key(machine, "timeout_event")]), {:stop, :committed}]}
          else
            {put_phase(machine, "done"), [{:materialize, :expire}]}
          end
      end
    end
  end

  defp expire_entry(handle, machine) do
    wait = Session.get(handle, :wait)
    machine = Map.put(machine, "expected", wait)

    if is_map(wait) and Map.get(wait, "source") == "wait_for" do
      {put_phase(machine, "busy"), [{:fact, {:delegates_busy, wait}}]}
    else
      expire(handle, machine, false)
    end
  end

  defp activation(handle, machine, read) do
    machine = put_phase(machine, "activation")
    done = put_phase(machine, "done")

    case ask(handle, :activation_next, key(machine, "router"), read) do
      :expire ->
        expire_entry(handle, machine)

      :materialize ->
        {done, [{:materialize, :until_wake}]}

      :wait ->
        {done, [{:stop, :wait}]}

      {:retry, retry_at} ->
        {done, [{:set_timer, :retry, retry_at}, {:stop, :wait}]}

      :resume ->
        {done, [{:cancel_timer, :retry}, {:materialize, :run}]}

      :run ->
        {done, [{:materialize, :run}]}

      :idle ->
        {done, [{:stop, :idle}]}

      {:error, reason} ->
        {done, [{:stop, {:error, reason}}]}

      other ->
        fail(:function_clause, [other])
    end
  end

  defp timeout_entry(handle, machine, read) do
    event =
      ask(handle, :wait_timeout_event, {key(machine, "wait_id"), key(machine, "source")}, read)

    if event == nil do
      {put_phase(machine, "done"), [{:stop, :ignored}]}
    else
      expire_entry(handle, Map.put(machine, "timeout_event", event))
    end
  end

  # -- Response classification --

  defp classify(handle, machine, read) do
    {kind, content, calls, pmeta, tmeta} = parts(key(machine, "response"))
    terminal_call = AgentLoop.classify_turn_outcome(calls)
    terminal? = match?({:settle, _}, terminal_call)

    plan =
      ask(
        handle,
        :prepare_response,
        {if(kind == :error, do: :other, else: kind), calls, terminal?,
         fact(machine, "source_ids"), fact(machine, "restricted")},
        read
      )

    {kind, content, calls, replaced?} =
      case plan do
        {:replace_calls, replacement} -> {:assistant, "", replacement, true}
        _ -> {kind, content, calls, false}
      end

    machine =
      machine
      |> Map.put("content", content)
      |> Map.put("calls", calls)
      |> Map.put("provider_meta", pmeta)
      |> Map.put("trace_meta", tmeta)
      |> Map.put("replaced_calls", replaced?)

    cond do
      kind == :error ->
        model_failure(handle, machine, content, true, read)

      kind == :final ->
        finalize(handle, machine, nil, read)

      kind != :assistant ->
        fail(:function_clause, [])

      true ->
        case AgentLoop.classify_turn_outcome(calls) do
          {:settle, decision} ->
            call = calls |> wrap() |> List.first()
            reply = map_get(decision, :reply)

            if is_map(reply) do
              reply_call = %{id: value_of(call, "id"), name: "call", args: reply}

              machine =
                machine
                |> Map.put("calls", [reply_call])
                |> Map.put("record_calls", calls)

              tool_turn(machine, map_get(decision, :outcome))
            else
              finalize(
                handle,
                machine,
                %{
                  "call" => call,
                  "outcome" => map_get(decision, :outcome),
                  "no_reply" => map_get(decision, :no_reply),
                  "declined" => map_get(decision, :declined)
                },
                read
              )
            end

          _ ->
            if wrap(calls) == [],
              do: finalize(handle, machine, nil, read),
              else: tool_turn(machine, nil)
        end
    end
  end

  # -- Helpers --

  defp ask(handle, name, args, read) when is_function(read, 1),
    do: Session.query(handle, name, args, read)

  defp ask(handle, name, args, _read),
    do: Session.query(handle, name, args)

  defp with_projected(handle, events, fun) do
    projected = Session.apply_batch(handle, events)

    try do
      fun.(projected)
    after
      Session.release(projected)
    end
  end

  defp notify(kind, data) when is_atom(kind), do: {:notify, kind, data}

  defp commit(events, hwm \\ nil, mode \\ nil) do
    opts = if hwm == nil, do: [], else: [{:hwm, hwm}]
    {:commit, events, opts, mode}
  end

  defp put_phase(machine, name), do: Map.put(machine, "phase", name)

  defp fact(machine, k), do: machine |> key("round") |> key(k)

  defp ack_hwm(machine) do
    snapshot = AgentLoop.integer_value(fact(machine, "id_snapshot"))
    if snapshot > 0, do: snapshot - 1, else: 0
  end

  defp parts({:final, content}), do: {:final, content, [], nil, %{}}
  defp parts({:final, content, tmeta}), do: {:final, content, [], nil, tmeta}
  defp parts({:final, content, pmeta, tmeta}), do: {:final, content, [], pmeta, tmeta}
  defp parts({:assistant, content, calls}), do: {:assistant, content, calls, nil, %{}}
  defp parts({:assistant, content, calls, pmeta}), do: {:assistant, content, calls, pmeta, %{}}

  defp parts({:assistant, content, calls, pmeta, tmeta}),
    do: {:assistant, content, calls, pmeta, tmeta}

  defp parts({:error, info}), do: {:error, info, [], nil, %{}}
  defp parts(_other), do: {:other, nil, [], nil, %{}}

  defp kind_of(response) when is_tuple(response) and tuple_size(response) >= 1,
    do: elem(response, 0)

  defp kind_of(_response), do: :other

  defp decode_round("await_intent"), do: :await_intent
  defp decode_round("await_tools"), do: :await_tools
  defp decode_round("await_results"), do: :await_results
  defp decode_round("settled"), do: :settled
  defp decode_round("failed"), do: :failed
  defp decode_round(_), do: :ready

  defp encode_round(:ready), do: "ready"
  defp encode_round(:await_intent), do: "await_intent"
  defp encode_round(:await_tools), do: "await_tools"
  defp encode_round(:await_results), do: "await_results"
  defp encode_round(:settled), do: "settled"
  defp encode_round(:failed), do: "failed"

  defp advance_round!(machine, event, expected) do
    {next, command} = AgentLoop.round_step(decode_round(key(machine, "rstate")), event)
    if command != expected, do: fail(:round_order, [])
    put(machine, "rstate", encode_round(next))
  end

  defp record_spec(machine, mode, extra) do
    Map.merge(
      %{
        "mode" => mode,
        "content" => key(machine, "content"),
        "calls" => key(machine, "calls"),
        "provider_meta" => key(machine, "provider_meta"),
        "trace_meta" => key(machine, "trace_meta"),
        "replaced_calls" => key(machine, "replaced_calls"),
        "vphase" => fact(machine, "vphase")
      },
      extra
    )
  end

  defp fresh?(handle, record),
    do: key(record, "base") == Session.get(handle, :next_message_id)

  defp status_event(sid, status),
    do: %{"type" => "status", "session_id" => sid, "status" => status}

  defp wait_set_event(handle, wait),
    do: %{"type" => "wait_set", "session_id" => Session.get(handle, :session_id), "wait" => wait}

  defp runaway_unsettled(sid, aid, content, nonce) do
    bytes = if is_binary(content), do: byte_size(content), else: 0

    %{
      "type" => "session_event",
      "event_id" => "runaway-unsettled-round:#{text(sid)}:#{text(aid)}:#{text(nonce)}",
      "kind" => "runaway_unsettled_round",
      "source" => "internal_runtime",
      "event" => %{"assistant_message_id" => aid, "content_bytes" => bytes},
      "created_at" => seconds()
    }
  end

  defp runaway_reset(sid, aid, calls, nonce) do
    %{
      "type" => "session_event",
      "event_id" => "runaway-guard-reset:#{text(sid)}:#{text(aid)}:#{text(nonce)}",
      "kind" => "runaway_guard_reset",
      "source" => "internal_runtime",
      "event" => %{"assistant_message_id" => aid, "tool_call_count" => length(wrap(calls))},
      "created_at" => seconds()
    }
  end

  defp admit_host_events!(events) do
    Enum.each(events, fn
      %MapSet{} = set ->
        Enum.each(MapSet.to_list(set), fn
          {k, kind} ->
            if kind in @host_forbidden and AgentLoop.type_key?(k) do
              fail(:invalid_host_event, [kind])
            end

          _ ->
            :ok
        end)

      event when is_map(event) and not is_struct(event) ->
        Enum.each(event, fn {k, kind} ->
          if kind in @host_forbidden and AgentLoop.type_key?(k) do
            fail(:invalid_host_event, [kind])
          end
        end)

      _event ->
        fail(:invalid_host_event, [:not_a_map])
    end)
  end

  defp settled?(events) do
    Enum.any?(events, fn event ->
      is_map(event) and Map.get(event, "kind") in @settled_kinds
    end)
  end

  defp now_ms, do: Session.now_ms()
  defp seconds, do: div(now_ms(), 1000)

  defp text(value) do
    TerminalReply.string_chars(value)
  catch
    :schema_error -> ""
  end

  defp put(map, k, v) when is_map(map), do: Map.put(map, k, v)
  defp put(other, _k, _v), do: other

  defp key(map, k) when is_map(map), do: Map.get(map, k)
  defp key(_map, _k), do: nil

  defp map_get(map, k) when is_map(map), do: Map.get(map, k)
  defp map_get(_map, _k), do: nil

  defp value_of(map, k) when is_map(map) do
    case Data.fetch_existing_atom(k) do
      {:ok, atom_key} ->
        if Map.has_key?(map, atom_key), do: Map.get(map, atom_key), else: Map.get(map, k)

      :error ->
        Map.get(map, k)
    end
  end

  defp value_of(_map, _k), do: nil

  defp truthy?(value), do: value != nil and value != false

  defp wrap(list) when is_list(list), do: list
  defp wrap(nil), do: []
  defp wrap(value), do: [value]

  defp as_list!(list) when is_list(list), do: list
  defp as_list!(value), do: fail(:badarg, [value])

  defp fail(tag, args), do: Session.raise_kernel({tag, args})
end
