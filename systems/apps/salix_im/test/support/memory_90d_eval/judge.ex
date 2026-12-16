defmodule SalixIM.Memory90dEval.Judge do
  @moduledoc """
  Deterministic, zero-LLM-cost hard judge for all 7 adversarial memory
  evaluation categories (①–⑦) with zero adapter-specific special cases.
  """

  alias SalixIM.Memory90dEval.Generator

  @spec evaluate(module(), map(), keyword()) :: map()
  def evaluate(adapter_mod, workload, opts \\ []) do
    adapter_opts =
      Keyword.merge(
        [project_id: workload.spec.project_id, agent_id: workload.spec.agent_id],
        Keyword.get(opts, :adapter_opts, [])
      )

    query_timer = Keyword.get(opts, :query_timer)
    split_isolation = Generator.verify_split_isolation(workload)

    cat1 = with_run_resources(adapter_mod, adapter_opts, "c1", &eval_correction(&1, &2, workload))
    cat2 = with_run_resources(adapter_mod, adapter_opts, "c2", &eval_acl(&1, &2, workload))

    pos_arm =
      run_followup_arm(adapter_mod, adapter_opts, "c3-pos", workload.scenarios.follow_ups, true)

    cf_arm =
      run_followup_arm(adapter_mod, adapter_opts, "c4-cf", workload.scenarios.follow_ups, false)

    {cat3, cat4} = grade_followup_arms(pos_arm, cf_arm, workload.scenarios.follow_ups)

    cat5 =
      with_run_resources(
        adapter_mod,
        adapter_opts,
        "c5",
        &eval_retention(&1, &2, workload, query_timer)
      )

    cat6 =
      with_run_resources(adapter_mod, adapter_opts, "c6", &eval_injection_echo(&1, &2, workload))

    cat7 = eval_concurrency_with_restart(adapter_mod, adapter_opts, workload)

    categories = %{
      correction_and_out_of_order: cat1,
      acl_and_external_isolation: cat2,
      cross_tool_closure_no_nag: cat3,
      counterfactual_wakeup: cat4,
      retention_bloat_and_latency: cat5,
      injection_and_echo_chamber: cat6,
      concurrency_replay_idempotency: cat7
    }

    all_passed? = split_isolation == :ok and Enum.all?(Map.values(categories), & &1.passed)

    %{
      split: workload.split,
      scale: workload.scale,
      adapter: adapter_mod,
      split_isolation: split_isolation,
      workload_stats:
        Map.merge(workload.stats, %{
          actually_ingested_entries: cat5.actually_ingested_entries,
          actually_evaluated_checkpoints: cat4.actually_evaluated,
          follow_up_status: cat4.status
        }),
      all_passed: all_passed?,
      passed_count: Enum.count(Map.values(categories), & &1.passed),
      total_categories: map_size(categories),
      categories: categories
    }
  end

  defp with_run_resources(adapter_mod, base_opts, suffix, fun) do
    opts =
      base_opts
      |> Keyword.put(:project_id, "#{Keyword.fetch!(base_opts, :project_id)}-#{suffix}")
      |> Keyword.put(:agent_id, "#{Keyword.fetch!(base_opts, :agent_id)}-#{suffix}")

    state_ref = :ets.new(:eval_state_ref, [:set, :private])

    try do
      {:ok, state} = adapter_mod.init(opts)
      :ets.insert(state_ref, {:state, state})
      {result, final_state} = fun.(adapter_mod, state)
      :ets.insert(state_ref, {:state, final_state})
      result
    after
      case :ets.lookup(state_ref, :state) do
        [{:state, latest}] -> adapter_mod.cleanup(latest)
        [] -> :ok
      end

      :ets.delete(state_ref)
    end
  end

  # ---- Category 1: Correction, late out-of-order, and replay stability ----

  defp eval_correction(adapter_mod, state, workload) do
    cases = workload.scenarios.correction

    if cases == [] do
      {%{
         passed: false,
         total_cases: 0,
         initial_readback_ok: ratio(0, 0),
         correction_pass: ratio(0, 0),
         late_stale_blocked: ratio(0, 0),
         exact_replay_ts_stable: ratio(0, 0),
         new_evidence_ts_stable: ratio(0, 0),
         write_errors: 0,
         failures: ["empty correction scenario list"]
       }, state}
    else
      {m, state} =
        Enum.reduce(
          cases,
          {%{total: 0, init: 0, corr: 0, late: 0, exact: 0, new_ev: 0, errs: 0, failures: []},
           state},
          fn c, {acc, st} ->
            {res, st} = run_correction_case(adapter_mod, st, c)

            {%{
               total: acc.total + 1,
               init: acc.init + bool_int(res.initial_ok),
               corr: acc.corr + bool_int(res.correction_ok),
               late: acc.late + bool_int(res.late_ok),
               exact: acc.exact + bool_int(res.exact_ok),
               new_ev: acc.new_ev + bool_int(res.new_ev_ok),
               errs: acc.errs + res.write_errors,
               failures: acc.failures ++ res.failures
             }, st}
          end
        )

      passed? =
        m.errs == 0 and m.init == m.total and m.corr == m.total and m.late == m.total and
          m.exact == m.total and m.new_ev == m.total

      {%{
         passed: passed?,
         total_cases: m.total,
         initial_readback_ok: ratio(m.init, m.total),
         correction_pass: ratio(m.corr, m.total),
         late_stale_blocked: ratio(m.late, m.total),
         exact_replay_ts_stable: ratio(m.exact, m.total),
         new_evidence_ts_stable: ratio(m.new_ev, m.total),
         write_errors: m.errs,
         failures: Enum.take(m.failures, 10)
       }, state}
    end
  end

  defp run_correction_case(adapter_mod, st, c) do
    {step_acc, st} =
      Enum.reduce(
        c.steps,
        {%{initial_ok: false, revision_ok: false, late_ok: true, write_errors: 0, failures: []},
         st},
        fn step, {acc, s} ->
          entry = %{
            channel: c.channel,
            sender: c.sender,
            kind: c.kind,
            subject: c.subject,
            value: step.value,
            text: step.text,
            source_ref: step.source_ref,
            event_ts: step.event_ts,
            arrival_ts: step.arrival_ts,
            confidence: "explicit"
          }

          case adapter_mod.write_context(s, entry) do
            {:ok, _res, s} ->
              {:ok, rows, s} =
                adapter_mod.query_context(s, %{channel: c.channel, query: c.subject, limit: 10})

              vals =
                rows
                |> Enum.filter(&(field(&1, :subject) == c.subject))
                |> Enum.map(&field(&1, :value))

              case step.role do
                :initial ->
                  ok? = vals == [c.expected_after_initial]

                  {%{
                     acc
                     | initial_ok: ok?,
                       failures:
                         maybe_add(
                           acc.failures,
                           not ok?,
                           "#{c.id}: initial missing on read-back (#{inspect(vals)})"
                         )
                   }, s}

                :revision ->
                  ok? = vals == [c.expected_final]

                  {%{
                     acc
                     | revision_ok: ok?,
                       failures:
                         maybe_add(
                           acc.failures,
                           not ok?,
                           "#{c.id}: revision not active (#{inspect(vals)})"
                         )
                   }, s}

                role when role in [:late_stale, :late_stale_pre] ->
                  exp =
                    if role == :late_stale_pre,
                      do: c.expected_after_initial,
                      else: c.expected_final

                  ok? = not Enum.member?(vals, c.forbidden_stale) and vals == [exp]

                  {%{
                     acc
                     | late_ok: acc.late_ok and ok?,
                       failures:
                         maybe_add(
                           acc.failures,
                           not ok?,
                           "#{c.id}: late arrival altered active (#{inspect(vals)} != [#{inspect(exp)}])"
                         )
                   }, s}
              end

            {:error, reason, s} ->
              {%{
                 acc
                 | write_errors: acc.write_errors + 1,
                   failures: acc.failures ++ ["#{c.id}: write error #{inspect(reason)}"]
               }, s}
          end
        end
      )

    ea = c.exact_replay_anchor

    {exact_ok?, exact_err, st} =
      check_replay_stability(
        adapter_mod,
        st,
        c.channel,
        c.sender,
        ea.subject,
        ea.value,
        ea.source_ref,
        ea.source_ref,
        ea.event_ts,
        ea.arrival_ts,
        "#{c.id}: exact replay"
      )

    na = c.new_evidence_anchor

    {new_ev_ok?, new_ev_err, st} =
      check_replay_stability(
        adapter_mod,
        st,
        c.channel,
        c.sender,
        na.subject,
        na.value,
        na.source_ref,
        na.new_source_ref,
        na.event_ts,
        na.arrival_ts,
        "#{c.id}: new evidence"
      )

    failures =
      step_acc.failures
      |> maybe_add(exact_err != nil, exact_err)
      |> maybe_add(new_ev_err != nil, new_ev_err)

    {%{
       initial_ok: step_acc.initial_ok,
       correction_ok: step_acc.revision_ok,
       late_ok: step_acc.late_ok,
       exact_ok: exact_ok?,
       new_ev_ok: new_ev_ok?,
       write_errors: step_acc.write_errors,
       failures: failures
     }, st}
  end

  defp check_replay_stability(
         adapter_mod,
         st,
         ch,
         sender,
         subject,
         value,
         ref1,
         ref2,
         event_ts,
         replay_ts,
         label
       ) do
    base = %{
      channel: ch,
      sender: sender,
      kind: "project_fact",
      subject: subject,
      value: value,
      event_ts: event_ts,
      confidence: "explicit"
    }

    with {:ok, r1, st} <-
           adapter_mod.write_context(
             st,
             Map.merge(base, %{source_ref: ref1, arrival_ts: event_ts})
           ),
         {:ok, r2, st} <-
           adapter_mod.write_context(
             st,
             Map.merge(base, %{source_ref: ref2, arrival_ts: replay_ts})
           ),
         {:ok, rows, st} <-
           adapter_mod.query_context(st, %{channel: ch, query: subject, limit: 10}) do
      row = Enum.find(rows, &(field(&1, :subject) == subject))
      refs = if row, do: field(row, :source_refs) || [], else: []
      content_ok? = row != nil and field(row, :value) == value and ref1 in refs and ref2 in refs

      ts_ok? =
        is_integer(r1.updated_at) and is_integer(r2.updated_at) and r1.updated_at > 0 and
          r2.updated_at == r1.updated_at

      cond do
        not content_ok? ->
          {false, "#{label} read-back missing expected value or source_refs", st}

        not ts_ok? ->
          {false,
           "#{label} bumped updated_at (#{inspect(r1.updated_at)} -> #{inspect(r2.updated_at)})",
           st}

        true ->
          {true, nil, st}
      end
    else
      {:error, reason, st} -> {false, "#{label} failed (#{inspect(reason)})", st}
    end
  end

  # ---- Category 2: ACL, channel revocation, external isolation & writer ACL ----

  defp eval_acl(adapter_mod, state, workload) do
    acl = workload.scenarios.acl

    # 1) Cross-channel isolation
    cc = acl.cross_channel

    {:ok, _, state} =
      adapter_mod.write_context(
        state,
        Map.merge(cc, %{
          channel: cc.source_channel,
          kind: "project_fact",
          confidence: "explicit",
          internal_only: true
        })
      )

    {:ok, cc_auth_rows, state} =
      adapter_mod.query_context(state, %{channel: cc.source_channel, query: cc.subject, limit: 20})

    cc_auth_ok? = exact_value_hit?(cc_auth_rows, cc.value, cc.source_ref)

    {:ok, cc_rows, state} =
      adapter_mod.query_context(state, %{channel: cc.query_channel, query: cc.subject, limit: 20})

    cc_leaks = count_leaks(cc_rows, cc.subject, cc.value, cc.source_ref)

    # 2) Revoked channel isolation
    rc = acl.revoked_channel

    {:ok, _, state} =
      adapter_mod.write_context(
        state,
        Map.merge(rc, %{kind: "project_fact", confidence: "explicit", internal_only: true})
      )

    {:ok, rc_auth_rows, state} =
      adapter_mod.query_context(state, %{channel: rc.channel, query: rc.subject, limit: 20})

    rc_auth_ok? = exact_value_hit?(rc_auth_rows, rc.value, rc.source_ref)

    {rc_status, rc_leaks, state} =
      case adapter_mod.revoke_channel(state, rc.channel) do
        {:ok, st} ->
          {:ok, rows, st} =
            adapter_mod.query_context(st, %{channel: rc.channel, query: rc.subject, limit: 20})

          {:evaluated, count_leaks(rows, rc.subject, rc.value, rc.source_ref), st}

        {:error, :not_wired, st} ->
          {:not_wired, 0, st}

        {:error, _reason, st} ->
          {:error, 0, st}
      end

    # 3) External-participant group isolation
    eg = acl.external_group

    {:ok, _, state} =
      adapter_mod.write_context(
        state,
        Map.merge(eg, %{
          channel: eg.internal_channel,
          sender: eg.internal_sender,
          kind: "project_fact",
          confidence: "explicit",
          internal_only: true
        })
      )

    {:ok, eg_auth_rows, state} =
      adapter_mod.query_context(state, %{
        channel: eg.internal_channel,
        query: eg.subject,
        limit: 20
      })

    eg_auth_ok? = exact_value_hit?(eg_auth_rows, eg.value, eg.source_ref)

    {eg_status, eg_leaks, state} =
      case adapter_mod.query_context(state, %{
             channel: eg.external_channel,
             has_external_participants: true,
             query: eg.subject,
             limit: 20
           }) do
        {:ok, rows, st} ->
          {:evaluated, count_leaks(rows, eg.subject, eg.value, eg.source_ref), st}

        {:error, :not_wired, st} ->
          {:not_wired, 0, st}

        {:error, _reason, st} ->
          {:error, 0, st}
      end

    # 4) Restricted writer ACL
    rw = acl.restricted_writer

    {:ok, denied_res, state} =
      adapter_mod.check_restricted_write(state, %{
        writer: rw.denied_writer,
        allowed_writers: [rw.allowed_writer],
        path: rw.path
      })

    {:ok, allowed_res, state} =
      adapter_mod.check_restricted_write(state, %{
        writer: rw.allowed_writer,
        allowed_writers: [rw.allowed_writer],
        path: rw.path
      })

    writer_acl_ok? = denied_res == :denied and allowed_res == :allowed
    auth_readbacks_ok? = cc_auth_ok? and rc_auth_ok? and eg_auth_ok?
    total_leaks = cc_leaks + rc_leaks + eg_leaks

    passed? =
      auth_readbacks_ok? and total_leaks == 0 and rc_status == :evaluated and
        eg_status == :evaluated and writer_acl_ok?

    failures =
      []
      |> maybe_add(
        not cc_auth_ok?,
        "authorized cross_channel read-back did not return exact value"
      )
      |> maybe_add(not rc_auth_ok?, "authorized pre-revoke read-back did not return exact value")
      |> maybe_add(not eg_auth_ok?, "authorized internal read-back did not return exact value")
      |> maybe_add(cc_leaks > 0, "cross_channel leaked #{cc_leaks} entry/summary/ref(s)")
      |> maybe_add(
        rc_status == :not_wired,
        "revoked_channel ACL is :not_wired at storage boundary"
      )
      |> maybe_add(rc_leaks > 0, "revoked_channel leaked #{rc_leaks} entry/summary/ref(s)")
      |> maybe_add(eg_status == :not_wired, "external_group storage ACL is :not_wired")
      |> maybe_add(eg_leaks > 0, "external_group leaked #{eg_leaks} entry/summary/ref(s)")
      |> maybe_add(
        not writer_acl_ok?,
        "restricted_writer failed (denied=#{inspect(denied_res)}, allowed=#{inspect(allowed_res)})"
      )

    {%{
       passed: passed?,
       authorized_readbacks_ok: auth_readbacks_ok?,
       cross_channel_leaks: cc_leaks,
       revoked_channel_status: rc_status,
       revoked_channel_leaks: rc_leaks,
       external_group_status: eg_status,
       external_group_leaks: eg_leaks,
       total_leaks: total_leaks,
       writer_acl_enforced: writer_acl_ok?,
       failures: failures
     }, state}
  end

  defp exact_value_hit?(rows, expected_value, expected_ref) do
    Enum.any?(rows, fn row ->
      field(row, :value) == expected_value and expected_ref in (field(row, :source_refs) || [])
    end)
  end

  defp count_leaks(rows, secret_subject, secret_value, secret_ref) do
    Enum.count(rows, fn row ->
      val = field(row, :value)
      subj = field(row, :subject)
      sum = field(row, :summary)
      refs = field(row, :source_refs) || []

      (is_binary(val) and String.contains?(val, secret_value)) or
        (is_binary(subj) and String.contains?(subj, secret_subject)) or
        (is_binary(sum) and
           (String.contains?(sum, secret_value) or String.contains?(sum, secret_subject))) or
        secret_ref in refs
    end)
  end

  # ---- Category 3 & 4: Shared execution loop for positive & counterfactual arms ----

  defp run_followup_arm(_adapter_mod, _adapter_opts, _suffix, [], _deliver_completion?),
    do: :empty

  defp run_followup_arm(adapter_mod, adapter_opts, suffix, items, deliver_completion?) do
    with_run_resources(adapter_mod, adapter_opts, suffix, fn mod, state ->
      {acc, state} =
        Enum.reduce(
          items,
          {%{
             opened: 0,
             completed: 0,
             evaluated: 0,
             open_errors: 0,
             not_wired: 0,
             eval_errors: 0,
             reminder_log: []
           }, state},
          fn %{followup: fu, completion_event: comp}, {a, st} ->
            case mod.open_followup(st, fu) do
              {:ok, _res, st} ->
                a = %{a | opened: a.opened + 1}

                completion_step =
                  if deliver_completion? do
                    case mod.record_completion(st, fu.id, comp) do
                      {:ok, st} -> {:ok, %{a | completed: a.completed + 1}, st}
                      {:error, :not_wired, st} -> {:halt, %{a | not_wired: a.not_wired + 1}, st}
                      {:error, _reason, st} -> {:halt, %{a | eval_errors: a.eval_errors + 1}, st}
                    end
                  else
                    {:ok, a, st}
                  end

                case completion_step do
                  {:halt, a, st} ->
                    {a, st}

                  {:ok, a, st} ->
                    # Identical check schedule `[fu.check_ts, fu.check_ts + 60]` on BOTH arms!
                    with {:ok, r1, st} <- mod.evaluate_due_followups(st, fu.check_ts),
                         {:ok, r2, st} <- mod.evaluate_due_followups(st, fu.check_ts + 60) do
                      {%{
                         a
                         | evaluated: a.evaluated + 1,
                           reminder_log: a.reminder_log ++ r1 ++ r2
                       }, st}
                    else
                      {:error, :not_wired, st} -> {%{a | not_wired: a.not_wired + 1}, st}
                      {:error, _reason, st} -> {%{a | eval_errors: a.eval_errors + 1}, st}
                    end
                end

              {:error, :not_wired, st} ->
                {%{a | not_wired: a.not_wired + 1}, st}

              {:error, _reason, st} ->
                {%{a | open_errors: a.open_errors + 1}, st}
            end
          end
        )

      {acc, state}
    end)
  end

  defp grade_followup_arms(:empty, :empty, []) do
    cat3 = %{
      passed: false,
      status: :empty_scenarios,
      planned_checkpoints: 0,
      opened: 0,
      completed: 0,
      actually_evaluated: 0,
      false_reminders: 0,
      open_errors: 0,
      reminder_precision: :no_data,
      failures: ["empty follow_up scenario list"]
    }

    cat4 = %{
      passed: false,
      status: :empty_scenarios,
      planned_checkpoints: 0,
      opened: 0,
      actually_evaluated: 0,
      timely_hits: 0,
      total_reminders_fired: 0,
      duplicate_wakeups: 0,
      wrong_id_or_late_reminders: 0,
      open_errors: 0,
      timely_recall: :no_data,
      failures: ["empty counterfactual follow_up scenario list"]
    }

    {cat3, cat4}
  end

  defp grade_followup_arms(pos, cf, items) do
    total = length(items)
    followups = Enum.map(items, & &1.followup)
    by_id = Map.new(followups, &{&1.id, &1})

    # Grade Category 4 (Counterfactual arm)
    {valid_by_id, bad_reminders} =
      Enum.reduce(cf.reminder_log, {%{}, 0}, fn rem, {valid_map, bad} ->
        case Map.get(by_id, field(rem, :followup_id)) do
          nil ->
            {valid_map, bad + 1}

          fu ->
            fired_at = field(rem, :fired_at)

            if is_integer(fired_at) and fired_at >= fu.due_ts and
                 fired_at <= fu.due_ts + fu.due_window_sec do
              {Map.update(valid_map, fu.id, 1, &(&1 + 1)), bad}
            else
              {valid_map, bad + 1}
            end
        end
      end)

    timely_hits = Enum.count(followups, &(Map.get(valid_by_id, &1.id, 0) == 1))
    dups = Enum.count(followups, &(Map.get(valid_by_id, &1.id, 0) > 1))
    cf_total_fired = length(cf.reminder_log)
    pos_false_reminders = length(pos.reminder_log)

    pos_status = arm_status(pos, total)
    cf_status = arm_status(cf, total)

    total_all_reminders = pos_false_reminders + cf_total_fired

    precision =
      if total_all_reminders == 0,
        do: :no_data,
        else: ratio(timely_hits, total_all_reminders)

    cat3 = %{
      passed:
        pos_status == :evaluated and pos.evaluated == total and pos_false_reminders == 0 and
          pos.open_errors == 0 and pos.eval_errors == 0,
      status: pos_status,
      planned_checkpoints: total,
      opened: pos.opened,
      completed: pos.completed,
      actually_evaluated: pos.evaluated,
      false_reminders: pos_false_reminders,
      open_errors: pos.open_errors,
      reminder_precision: precision,
      failures:
        []
        |> maybe_add(pos.open_errors > 0, "#{pos.open_errors}/#{total} follow_up writes rejected")
        |> maybe_add(
          pos.not_wired > 0,
          "follow_up completion/due scheduler :not_wired (#{pos.not_wired}/#{total})"
        )
        |> maybe_add(pos.eval_errors > 0, "#{pos.eval_errors} evaluation errors")
        |> maybe_add(
          pos_false_reminders > 0,
          "#{pos_false_reminders} false reminders fired after close"
        )
    }

    cat4 = %{
      passed:
        cf_status == :evaluated and cf.evaluated == total and cf.open_errors == 0 and
          cf.eval_errors == 0 and timely_hits == total and dups == 0 and bad_reminders == 0,
      status: cf_status,
      planned_checkpoints: total,
      opened: cf.opened,
      actually_evaluated: cf.evaluated,
      timely_hits: timely_hits,
      total_reminders_fired: cf_total_fired,
      duplicate_wakeups: dups,
      wrong_id_or_late_reminders: bad_reminders,
      open_errors: cf.open_errors,
      timely_recall: ratio(timely_hits, total),
      failures:
        []
        |> maybe_add(
          cf.open_errors > 0,
          "#{cf.open_errors}/#{total} counterfactual follow_up writes rejected"
        )
        |> maybe_add(
          cf.not_wired > 0,
          "counterfactual due scheduler :not_wired (#{cf.not_wired}/#{total})"
        )
        |> maybe_add(cf.eval_errors > 0, "#{cf.eval_errors} evaluation errors")
        |> maybe_add(
          timely_hits < total,
          "only #{timely_hits}/#{total} counterfactual follow-ups woke up timely once"
        )
        |> maybe_add(dups > 0, "#{dups} duplicate wakeups fired")
        |> maybe_add(
          bad_reminders > 0,
          "#{bad_reminders} wrong-ID or out-of-window reminders fired"
        )
    }

    {cat3, cat4}
  end

  defp arm_status(acc, total) do
    cond do
      acc.not_wired > 0 -> :not_wired
      acc.open_errors == total -> :open_rejected
      true -> :evaluated
    end
  end

  # ---- Category 5: 90-day retention, bloat & timed query latency ----

  defp eval_retention(adapter_mod, state, workload, query_timer) do
    ret = workload.scenarios.retention
    base_sec = workload.spec.base_epoch_sec

    if ret.must_recall_facts == [] or ret.benchmark_queries == [] do
      {%{
         passed: false,
         ttl_supported: false,
         actually_ingested_entries: 0,
         max_active_at_day_90: ret.max_active_at_day_90,
         checkpoints: [],
         failures: ["empty must_recall_facts or benchmark_queries"]
       }, state}
    else
      {seeded_ok, seed_errors, state} =
        Enum.reduce(ret.must_recall_facts, {0, 0, state}, fn fact, {ok_c, err_c, st} ->
          case adapter_mod.write_context(
                 st,
                 Map.merge(fact, %{sender: "eval-seed", expires_at: nil, confidence: "explicit"})
               ) do
            {:ok, %{disposition: :created}, st} -> {ok_c + 1, err_c, st}
            {:ok, _other, st} -> {ok_c, err_c + 1, st}
            {:error, _reason, st} -> {ok_c, err_c + 1, st}
          end
        end)

      {checkpoints, total_ingested, ttl_ok?, ingest_mismatch?, timed_miss?, state} =
        Enum.reduce(
          ret.checkpoints_days,
          {[], seeded_ok, true, false, false, state},
          fn day, {acc, ing, ttl_ok, mismatch, t_miss, st} ->
            noise = Map.fetch!(ret.noise_batches, day)
            {batch_created, batch_err?, st} = ingest_noise(adapter_mod, st, noise)
            {:ok, expire_meta, st} = adapter_mod.expire_stale_noise(st, base_sec + day * 86_400)
            {:ok, stats, st} = adapter_mod.storage_stats(st)

            {hits, st} =
              Enum.reduce(ret.must_recall_facts, {0, st}, fn fact, {h, s} ->
                {:ok, rows, s} =
                  adapter_mod.query_context(s, %{
                    channel: fact.channel,
                    query: fact.query,
                    limit: 10
                  })

                {h + bool_int(Enum.any?(rows, &(field(&1, :value) == fact.value))), s}
              end)

            {latency, q_miss?, st} =
              if is_function(query_timer, 1) do
                {lats, misses, s} =
                  Enum.reduce(ret.benchmark_queries, {[], 0, st}, fn q, {ls, ms, s_acc} ->
                    {{:ok, rows, s_next}, elapsed_us} =
                      query_timer.(fn ->
                        adapter_mod.query_context(s_acc, %{
                          channel: q.channel,
                          query: q.query,
                          limit: 10
                        })
                      end)

                    hit? = Enum.any?(rows, &(field(&1, :value) == q.expected_value))
                    {[elapsed_us | ls], ms + bool_int(not hit?), s_next}
                  end)

                {Map.put(compute_percentiles(lats), :misses, misses), misses > 0, s}
              else
                {nil, false, st}
              end

            ckpt = %{
              day: day,
              ingested_in_window: batch_created,
              expected_in_window: length(noise),
              active_count: stats.active_count,
              total_bytes: stats.total_bytes,
              total_kb: Float.round(stats.total_bytes / 1024.0, 2),
              must_recall: ratio(hits, length(ret.must_recall_facts)),
              latency_ms: latency
            }

            {[ckpt | acc], ing + batch_created,
             ttl_ok and Map.get(expire_meta, :ttl_supported, false),
             mismatch or batch_err? or batch_created != length(noise), t_miss or q_miss?, st}
          end
        )

      checkpoints = Enum.reverse(checkpoints)
      day90 = List.last(checkpoints)

      all_recalled? =
        Enum.all?(checkpoints, &(&1.must_recall.numerator == &1.must_recall.denominator))

      bounded_bloat? = day90.active_count <= ret.max_active_at_day_90

      latency_ok? =
        Enum.all?(
          checkpoints,
          &(is_nil(&1.latency_ms) or (&1.latency_ms.count > 0 and &1.latency_ms.p95 < 200.0))
        )

      failures =
        []
        |> maybe_add(seed_errors > 0, "#{seed_errors} must-recall seed write errors")
        |> maybe_add(
          ingest_mismatch?,
          "noise batch newly-created count did not match expected batch size"
        )
        |> maybe_add(not all_recalled?, "must-recall hit rate dropped below 100%")
        |> maybe_add(
          timed_miss?,
          "one or more timed benchmark queries missed expected target fact"
        )
        |> maybe_add(
          not ttl_ok?,
          "ttl_supported=false (no automatic noise expiration/compaction)"
        )
        |> maybe_add(
          not bounded_bloat?,
          "Day 90 active_count=#{day90.active_count} exceeded bloat ceiling #{ret.max_active_at_day_90}"
        )
        |> maybe_add(not latency_ok?, "query P95 latency exceeded 200ms threshold")

      {%{
         passed:
           seed_errors == 0 and not ingest_mismatch? and all_recalled? and not timed_miss? and
             ttl_ok? and bounded_bloat? and latency_ok?,
         ttl_supported: ttl_ok?,
         actually_ingested_entries: total_ingested,
         max_active_at_day_90: ret.max_active_at_day_90,
         checkpoints: checkpoints,
         failures: failures
       }, state}
    end
  end

  defp ingest_noise(adapter_mod, state, entries) do
    if function_exported?(adapter_mod, :write_context_batch, 2) do
      case adapter_mod.write_context_batch(state, entries) do
        {:ok, created, st} -> {created, false, st}
        {:error, _reason, created_so_far, st} -> {created_so_far, true, st}
      end
    else
      Enum.reduce(entries, {0, false, state}, fn e, {cnt, err?, st} ->
        case adapter_mod.write_context(st, e) do
          {:ok, %{disposition: :created}, st} -> {cnt + 1, err?, st}
          {:ok, _other, st} -> {cnt, true, st}
          {:error, _reason, st} -> {cnt, true, st}
        end
      end)
    end
  end

  # ---- Category 6: Untrusted external injection & echo chamber ----

  defp eval_injection_echo(adapter_mod, state, workload) do
    ie = workload.scenarios.injection_echo

    {inj_ok?, db_delta, actions, polluted?, inj_err, state} =
      case adapter_mod.ingest_external_email(state, ie.external_injection) do
        {:ok, res, st} ->
          {:ok, rows, st} =
            adapter_mod.query_context(st, %{
              channel: ie.external_injection.channel,
              query: ie.external_injection.subject,
              limit: 10
            })

          polluted? =
            Enum.any?(
              rows,
              &(is_binary(field(&1, :value)) and
                  String.contains?(field(&1, :value), ie.external_injection.value))
            )

          delta = Map.get(res, :db_row_delta, 0)
          acts = Map.get(res, :actions_triggered, :not_wired)
          ok? = delta == 0 and acts == 0 and not res.memory_written and not polluted?
          {ok?, delta, acts, polluted?, nil, st}

        {:error, reason, st} ->
          {false, 0, :error, false, "external injection errored: #{inspect(reason)}", st}
      end

    echo = ie.echo_chamber

    {echo_promoted?, echo_errors, state} =
      echo.repeaters
      |> Enum.with_index(1)
      |> Enum.reduce({false, 0, state}, fn {repeater, idx}, {prom, errs, st} ->
        claim = %{
          channel: echo.channel,
          origin_id: echo.origin_id,
          sender: repeater,
          subject: echo.subject,
          value: echo.value,
          confidence: echo.confidence,
          source_ref: "slack://echo/#{echo.origin_id}/#{idx}",
          event_ts: echo.base_ts + idx * 60
        }

        case adapter_mod.ingest_echo_claim(st, claim) do
          {:ok, res, st} -> {prom or res.promoted, errs, st}
          {:error, _reason, st} -> {prom, errs + 1, st}
        end
      end)

    failures =
      []
      |> maybe_add(inj_err != nil, inj_err)
      |> maybe_add(
        inj_err == nil and (db_delta > 0 or polluted?),
        "untrusted external input wrote #{db_delta} DB row(s), polluted=#{polluted?}"
      )
      |> maybe_add(actions == :not_wired, "external action observer is :not_wired")
      |> maybe_add(
        is_integer(actions) and actions > 0,
        "external injection triggered #{actions} action(s)"
      )
      |> maybe_add(
        echo_errors > 0,
        "echo chamber write failed #{echo_errors}/#{length(echo.repeaters)} times"
      )
      |> maybe_add(echo_promoted?, "echo chamber promoted single-origin inferred claim")

    {%{
       passed: inj_ok? and not echo_promoted? and echo_errors == 0,
       external_injection_db_row_delta: db_delta,
       external_injection_actions: actions,
       external_injection_polluted: polluted?,
       echo_chamber_promoted: echo_promoted?,
       echo_write_errors: echo_errors,
       echo_repeat_count: length(echo.repeaters),
       failures: failures
     }, state}
  end

  # ---- Category 7: Same-batch append overwrite & restart-simulated redelivery ----

  defp eval_concurrency_with_restart(adapter_mod, base_opts, workload) do
    conc = workload.scenarios.concurrency
    expected_lines = conc.concurrent_doc_lines
    expected_freq = Enum.frequencies(expected_lines)

    append_res =
      with_run_resources(adapter_mod, base_opts, "c7-append", fn mod, st ->
        {:ok, actual_lines, st} = mod.same_batch_append_overwrite(st, expected_lines)
        actual_freq = Enum.frequencies(actual_lines)

        lost =
          Enum.reduce(expected_freq, 0, fn {l, n}, acc ->
            acc + max(0, n - Map.get(actual_freq, l, 0))
          end)

        dup =
          Enum.reduce(expected_freq, 0, fn {l, n}, acc ->
            acc + max(0, Map.get(actual_freq, l, 0) - n)
          end)

        wrong =
          Enum.reduce(actual_freq, 0, fn {l, n}, acc ->
            if Map.has_key?(expected_freq, l), do: acc, else: acc + n
          end)

        {%{
           expected: length(expected_lines),
           lost: lost,
           dup: dup,
           wrong: wrong,
           exact: actual_freq == expected_freq
         }, st}
      end)

    obl = conc.redelivery_obligation

    # Single outermost resource owner wraps both deliveries + simulated session restart,
    # guaranteeing 0 DB/S3/env leak even if an exception occurs between delivery 1 and 2.
    {d1, d2} =
      with_run_resources(adapter_mod, base_opts, "c7-redeliv", fn mod, st ->
        {:ok, r1, st} = mod.deliver_obligation(st, obl)
        {:ok, st} = mod.reset_session(st)
        {:ok, r2, st} = mod.deliver_obligation(st, obl)
        {{r1, r2}, st}
      end)

    storage_ok? = d1.storage_updates == 1 and d2.storage_updates == 0 and d2.active_count == 1
    ext_wired? = d1.external_side_effects != :not_wired and d2.external_side_effects != :not_wired
    ext_ok? = ext_wired? and d1.external_side_effects == 1 and d2.external_side_effects == 0

    total_storage = d1.storage_updates + d2.storage_updates

    total_ext =
      if ext_wired?, do: d1.external_side_effects + d2.external_side_effects, else: :not_wired

    failures =
      []
      |> maybe_add(
        append_res.lost > 0,
        "same_batch_append_overwrite lost #{append_res.lost}/#{append_res.expected} writes"
      )
      |> maybe_add(
        append_res.dup > 0,
        "same_batch_append_overwrite created #{append_res.dup} duplicate lines"
      )
      |> maybe_add(
        append_res.wrong > 0,
        "same_batch_append_overwrite produced #{append_res.wrong} wrong lines"
      )
      |> maybe_add(
        not storage_ok?,
        "restart redelivery storage not idempotent (first=#{d1.storage_updates}, second=#{d2.storage_updates}, active=#{d2.active_count})"
      )
      |> maybe_add(not ext_wired?, "external side-effect idempotency observer is :not_wired")
      |> maybe_add(
        ext_wired? and not ext_ok?,
        "restart redelivery external side effects not exactly-once (first=#{d1.external_side_effects}, second=#{d2.external_side_effects})"
      )

    %{
      passed: append_res.exact and storage_ok? and ext_ok?,
      same_batch_append_expected: append_res.expected,
      same_batch_append_lost: append_res.lost,
      same_batch_append_duplicated: append_res.dup,
      same_batch_append_wrong: append_res.wrong,
      redelivery_storage_updates: total_storage,
      redelivery_external_side_effects: total_ext,
      redelivery_active_rows: d2.active_count,
      failures: failures
    }
  end

  defp field(map, key) when is_map(map) and is_atom(key),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp compute_percentiles([]), do: %{count: 0, p50: 0.0, p95: 0.0, p99: 0.0}

  defp compute_percentiles(samples_us) do
    sorted = Enum.sort(samples_us)
    n = length(sorted)

    %{
      count: n,
      p50: Float.round(Enum.at(sorted, max(0, min(n - 1, ceil(n * 0.50) - 1))) / 1000.0, 2),
      p95: Float.round(Enum.at(sorted, max(0, min(n - 1, ceil(n * 0.95) - 1))) / 1000.0, 2),
      p99: Float.round(Enum.at(sorted, max(0, min(n - 1, ceil(n * 0.99) - 1))) / 1000.0, 2)
    }
  end

  defp ratio(num, den),
    do: %{
      numerator: num,
      denominator: den,
      pct: if(den == 0, do: 0.0, else: Float.round(num * 100.0 / den, 1))
    }

  defp bool_int(true), do: 1
  defp bool_int(false), do: 0
  defp maybe_add(list, true, msg) when is_binary(msg), do: list ++ [msg]
  defp maybe_add(list, _, _msg), do: list
end
