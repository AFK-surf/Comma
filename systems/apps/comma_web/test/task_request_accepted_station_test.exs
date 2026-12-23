defmodule CommaWeb.TaskRequestAcceptedStationTest do
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo

  @moduletag :capture_log

  import CommaWeb.TestTaskRequestSupport,
    except: [all_enqueued: 1, perform_job: 2, perform_job: 3]

  import CommaWeb.TaskRequestAcceptedSupport,
    except: [all_enqueued: 1, perform_job: 2, perform_job: 3]

  alias CommaWeb.TestTaskRequestSupport.{
    RequestWorker,
    SplitSnapshotSessionActivity,
    DelayedAgentDelivery,
    ControlledTaskStations,
    UnreadableMessages,
    ScriptedMessages,
    FinishedBeforeBound,
    FailingObserver
  }

  setup do: setup_task_request!()

  describe "a request the owner accepted as a Task" do
    setup do: setup_accepted_task_request!()

    defp accept_station_request!(c, text, device_id) do
      sent = ask!(c, %{}, text)

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept",
                 json: %{"runs_on" => %{"kind" => "station", "device_id" => device_id}}
               )
               |> expect_status(200)

      settle()

      assert {:ok, [row]} = SalixStore.StationTaskSessions.of_task(c.group, task_id)

      view = %{
        tenant_id: row.tenant_id,
        group_id: row.group_id,
        device_id: row.device_id
      }

      {sent, task_id, view}
    end

    test "Station task_turn_failed fails the Task directly and after progress without sending any reply",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)

      # Case 1: direct task_turn_failed
      {sent1, task1, view1} = accept_station_request!(c, "Run station job 1", "dev-turn-fail-1")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view1, %{
                 "task" => task1,
                 "session" => "ember:c-1",
                 "text" => "⚠️ This turn failed",
                 "key" => "turn-fail-direct",
                 "turn_failed" => "exited",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task1)["status"] in ["failed", "ready_for_review"] end)

      rec1 = task_record(c, task1)
      assert rec1["status"] == "failed"
      assert get_in(rec1, ["metadata", "task_request", "first_result_seq"]) == nil
      run_receipts!(task1)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent1["id"])
      assert tell_jobs(sent1["id"]) == []

      # Case 2: intermediate progress then task_turn_failed
      {sent2, task2, view2} = accept_station_request!(c, "Run station job 2", "dev-turn-fail-2")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view2, %{
                 "task" => task2,
                 "session" => "ember:c-1",
                 "text" => "Intermediate progress...",
                 "key" => "turn-fail-progress",
                 "answered_through_seq" => 1
               })

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view2, %{
                 "task" => task2,
                 "session" => "ember:c-1",
                 "text" => "⚠️ This turn failed",
                 "key" => "turn-fail-after-progress",
                 "turn_failed" => "exited",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task2)["status"] in ["failed", "ready_for_review"] end)

      rec2 = task_record(c, task2)
      assert rec2["status"] == "failed"
      assert get_in(rec2, ["metadata", "task_request", "first_result_seq"]) == nil
      run_receipts!(task2)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent2["id"])
      assert tell_jobs(sent2["id"]) == []
    end

    test "Station task_run_blocked keeps the Task active without sending progress or error, then delivers the recovered reply once",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session:
            {:ok, %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "no account"}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)

      {sent, task_id, view} = accept_station_request!(c, "Run blocked station job", "dev-blocked")

      # Intermediate progress then task_run_blocked (answered_through_seq: 0)
      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Starting work...",
                 "key" => "blocked-progress",
                 "answered_through_seq" => 1
               })

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "⚠️ cannot start: no account",
                 "key" => "blocked-notice",
                 "cannot_start" => %{"error" => "no account"},
                 "answered_through_seq" => 0
               })

      settle_after(120_000)
      assert task_record(c, task_id)["status"] == "active"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent["id"]) == []

      # Station recovers and posts Current result
      ControlledTaskStations.update(%{
        session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
      })

      assert {:ok, %{"seq" => 4}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Current result",
                 "key" => "blocked-recovered",
                 "declared" => "all_done",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)

      final_rec = task_record(c, task_id)
      assert final_rec["status"] == "ready_for_review"
      assert get_in(final_rec, ["metadata", "task_request", "first_result_seq"]) == 4

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Current result"} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])
    end

    test "Station stale answered_through_seq reply and stale task_turn_failed are ignored after owner retry seq=2; current epoch and legacy Station reply once",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 2, vm_status: nil}},
          session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)

      # Case 1A: stale answered_through_seq=1 reply with session :idle
      {sent_a, task_a, view_a} = accept_station_request!(c, "Stale station A", "dev-stale-a")

      assert {:ok, %{"seq" => 2}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_a,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Updated instruction A",
                   "client_request_id" => "stale-station-a-" <> task_a
                 }
               )

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view_a, %{
                 "task" => task_a,
                 "session" => "ember:c-1",
                 "text" => "Old answer",
                 "key" => "stale-a-old",
                 "declared" => "all_done",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      assert task_record(c, task_a)["status"] == "active"

      assert get_in(task_record(c, task_a), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent_a["id"]) == []

      assert {:ok, %{"seq" => 4}} =
               SalixWeb.StationTasks.post(view_a, %{
                 "task" => task_a,
                 "session" => "ember:c-1",
                 "text" => "Current result",
                 "key" => "stale-a-current",
                 "declared" => "all_done",
                 "answered_through_seq" => 2
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_a)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_a)["status"] == "ready_for_review"
      assert get_in(task_record(c, task_a), ["metadata", "task_request", "first_result_seq"]) == 4

      run_receipts!(task_a)

      assert %{"sender_status" => "replied", "reply" => "Current result"} =
               sent_view(c, sent_a["id"])

      assert [_tell] = tell_jobs(sent_a["id"])

      # Case 1B: stale answered_through_seq=1 reply with session :cannot_start, pending: 1
      ControlledTaskStations.update(%{
        session: {:ok, %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "no account"}}
      })

      {sent_b, task_b, view_b} = accept_station_request!(c, "Stale station B", "dev-stale-b")

      assert {:ok, %{"seq" => 2}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_b,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Updated instruction B",
                   "client_request_id" => "stale-station-b-" <> task_b
                 }
               )

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view_b, %{
                 "task" => task_b,
                 "session" => "ember:c-1",
                 "text" => "Old answer",
                 "key" => "stale-b-old",
                 "declared" => "all_done",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      assert task_record(c, task_b)["status"] == "active"

      assert get_in(task_record(c, task_b), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent_b["id"]) == []

      ControlledTaskStations.update(%{
        session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
      })

      assert {:ok, %{"seq" => 4}} =
               SalixWeb.StationTasks.post(view_b, %{
                 "task" => task_b,
                 "session" => "ember:c-1",
                 "text" => "Current result",
                 "key" => "stale-b-current",
                 "declared" => "all_done",
                 "answered_through_seq" => 2
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_b)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_b)["status"] == "ready_for_review"
      assert get_in(task_record(c, task_b), ["metadata", "task_request", "first_result_seq"]) == 4

      run_receipts!(task_b)

      assert %{"sender_status" => "replied", "reply" => "Current result"} =
               sent_view(c, sent_b["id"])

      assert [_tell] = tell_jobs(sent_b["id"])

      # Case 2: stale task_turn_failed (answered_through_seq=1) after retry seq=2 does not kill epoch 2
      {sent_c, task_c, view_c} = accept_station_request!(c, "Stale fail C", "dev-stale-c")

      assert {:ok, %{"seq" => 2}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_c,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Retry after stale fail C",
                   "client_request_id" => "stale-station-c-" <> task_c
                 }
               )

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view_c, %{
                 "task" => task_c,
                 "session" => "ember:c-1",
                 "text" => "⚠️ Old turn failed",
                 "key" => "stale-c-fail",
                 "turn_failed" => "exited",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      assert task_record(c, task_c)["status"] == "active"

      assert {:ok, %{"seq" => 4}} =
               SalixWeb.StationTasks.post(view_c, %{
                 "task" => task_c,
                 "session" => "ember:c-1",
                 "text" => "Recovered epoch 2 answer",
                 "key" => "stale-c-current",
                 "declared" => "all_done",
                 "answered_through_seq" => 2
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_c)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_c)["status"] == "ready_for_review"
      assert get_in(task_record(c, task_c), ["metadata", "task_request", "first_result_seq"]) == 4

      run_receipts!(task_c)

      assert %{"sender_status" => "replied", "reply" => "Recovered epoch 2 answer"} =
               sent_view(c, sent_c["id"])

      assert [_tell] = tell_jobs(sent_c["id"])

      # Case 3 (control): normal answered_through_seq=1 and legacy Station (no answered_through_seq) both reply once
      ControlledTaskStations.update(%{
        standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}}
      })

      for {label, extra_params, reply_text} <- [
            {"normal-seq1", %{"answered_through_seq" => 1}, "Normal station reply"},
            {"legacy-no-seq", %{}, "Legacy station reply"}
          ] do
        {sent_ctl, task_ctl, view_ctl} =
          accept_station_request!(c, "Control #{label}", "dev-ctl-" <> label)

        assert {:ok, %{"seq" => 2}} =
                 SalixWeb.StationTasks.post(
                   view_ctl,
                   Map.merge(
                     %{
                       "task" => task_ctl,
                       "session" => "ember:c-1",
                       "text" => reply_text,
                       "key" => "ctl-" <> label,
                       "declared" => "all_done"
                     },
                     extra_params
                   )
                 )

        settle_after(120_000)

        settle_until(fn ->
          task_record(c, task_ctl)["status"] in ["ready_for_review", "failed"]
        end)

        assert task_record(c, task_ctl)["status"] == "ready_for_review"
        run_receipts!(task_ctl)

        assert %{"sender_status" => "replied", "reply" => ^reply_text} =
                 sent_view(c, sent_ctl["id"])

        assert [_tell] = tell_jobs(sent_ctl["id"])
      end
    end

    test "Station station_notice stopped fails the Task without sending the notice or prior progress, and a reopen delivers the new reply; generic station_notice is ignored",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)

      # Case 1: direct stop -> failed, 0 tell; reopen -> new answer delivered once.
      {sent1, task1, view1} = accept_station_request!(c, "Stoppable station job 1", "dev-stop-1")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view1, %{
                 "task" => task1,
                 "session" => "ember:c-1",
                 "text" => "已停止当前任务",
                 "key" => "stop-direct",
                 "station_notice" => "stopped",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task1)["status"] in ["failed", "ready_for_review"] end)
      assert task_record(c, task1)["status"] == "failed"

      assert get_in(task_record(c, task1), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      run_receipts!(task1)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent1["id"])
      assert tell_jobs(sent1["id"]) == []

      # Owner reopens with a new message and Station answers.
      ControlledTaskStations.update(%{
        standing: {:ok, %{place: :device, connected?: true, sent: 3, vm_status: nil}}
      })

      assert {:ok, %{"seq" => 3}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task1,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Resume after stop",
                   "client_request_id" => "reopen-after-stop-" <> task1
                 }
               )

      settle_until(fn -> task_record(c, task1)["status"] == "active" end)

      assert {:ok, %{"seq" => 4}} =
               SalixWeb.StationTasks.post(view1, %{
                 "task" => task1,
                 "session" => "ember:c-1",
                 "text" => "Final answer after reopen",
                 "key" => "stop-reopen-reply",
                 "declared" => "all_done",
                 "answered_through_seq" => 3
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task1)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task1)["status"] == "ready_for_review"
      assert get_in(task_record(c, task1), ["metadata", "task_request", "first_result_seq"]) == 4
      run_receipts!(task1)

      assert %{"sender_status" => "replied", "reply" => "Final answer after reopen"} =
               sent_view(c, sent1["id"])

      assert [_tell] = tell_jobs(sent1["id"])

      # Case 2: intermediate progress then stopped -> failed, neither progress nor stopped notice sent.
      ControlledTaskStations.update(%{
        standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}}
      })

      {sent2, task2, view2} = accept_station_request!(c, "Stoppable station job 2", "dev-stop-2")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view2, %{
                 "task" => task2,
                 "session" => "ember:c-1",
                 "text" => "Intermediate progress...",
                 "key" => "stop-progress",
                 "answered_through_seq" => 1
               })

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view2, %{
                 "task" => task2,
                 "session" => "ember:c-1",
                 "text" => "已停止当前任务",
                 "key" => "stop-after-progress",
                 "station_notice" => "stopped",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task2)["status"] in ["failed", "ready_for_review"] end)
      assert task_record(c, task2)["status"] == "failed"

      assert get_in(task_record(c, task2), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      run_receipts!(task2)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent2["id"])
      assert tell_jobs(sent2["id"]) == []

      # Case 3: generic station_notice: true is never treated as a reply; subsequent real reply sends once.
      {sent3, task3, view3} = accept_station_request!(c, "Station notice job 3", "dev-notice-3")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view3, %{
                 "task" => task3,
                 "session" => "ember:c-1",
                 "text" => "Repository checkout failed",
                 "key" => "generic-station-notice",
                 "station_notice" => true,
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      assert task_record(c, task3)["status"] == "active"

      assert get_in(task_record(c, task3), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent3["id"]) == []

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view3, %{
                 "task" => task3,
                 "session" => "ember:c-1",
                 "text" => "Real answer after notice",
                 "key" => "generic-station-real-reply",
                 "declared" => "all_done",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task3)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task3)["status"] == "ready_for_review"
      assert get_in(task_record(c, task3), ["metadata", "task_request", "first_result_seq"]) == 3
      run_receipts!(task3)

      assert %{"sender_status" => "replied", "reply" => "Real answer after notice"} =
               sent_view(c, sent3["id"])

      assert [_tell] = tell_jobs(sent3["id"])
    end

    test "when the current epoch answer (seq=3) arrives before a late old answer (seq=4), the Task still enters review with seq=3",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 2, vm_status: nil}},
          session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)

      {sent, task_id, view} =
        accept_station_request!(c, "Current before late old", "dev-cur-before-old")

      assert {:ok, %{"seq" => 2}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Updated instruction",
                   "client_request_id" => "cur-before-old-" <> task_id
                 }
               )

      # Current answer (epoch 2) lands first at seq=3 without declared.
      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Current answer",
                 "key" => "cur-before-old-seq3",
                 "answered_through_seq" => 2
               })

      # Late old answer (epoch 1) lands afterwards at seq=4 without declared.
      assert {:ok, %{"seq" => 4}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Late old answer",
                 "key" => "cur-before-old-seq4",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)

      final_rec = task_record(c, task_id)
      assert final_rec["status"] == "ready_for_review"
      assert get_in(final_rec, ["metadata", "task_request", "first_result_seq"]) == 3

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Current answer"} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])
    end

    test "Station self-reviewing Task never freezes intermediate progress on :unknown (>10m) and delivers the final answer once :idle",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session: {:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)
      recheck_ms = SalixIM.StationTaskWatch.config()[:recheck_ms]

      {sent, task_id, view} =
        accept_station_request!(c, "Long-running station job 1", "dev-unknown-1")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Preliminary estimate 10. Still checking.",
                 "key" => "unknown-progress-1",
                 "answered_through_seq" => 1
               })

      settle_after(61_000)
      settle_after(599_000)
      assert task_record(c, task_id)["status"] == "active"

      # Inject a single :unknown outage on the next recheck window, then switch back to :running.
      ControlledTaskStations.update(%{session: :unknown})
      settle_after(recheck_ms + 1_001)

      ControlledTaskStations.update(%{
        session: {:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}}
      })

      assert task_record(c, task_id)["status"] == "active"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent["id"]) == []

      # Station finishes and posts the verified final answer.
      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Verified answer 12.",
                 "key" => "unknown-final-1",
                 "declared" => "all_done",
                 "answered_through_seq" => 1
               })

      ControlledTaskStations.update(%{
        session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
      })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_id)["status"] == "ready_for_review"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               3

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Verified answer 12."} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])
    end

    test "Station self-reviewing Task that hits :unknown (>10m) and then stops fails without sending intermediate progress",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session: {:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)
      recheck_ms = SalixIM.StationTaskWatch.config()[:recheck_ms]

      {sent, task_id, view} =
        accept_station_request!(c, "Long-running station job 2", "dev-unknown-2")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Preliminary estimate 10. Still checking.",
                 "key" => "unknown-progress-2",
                 "answered_through_seq" => 1
               })

      settle_after(61_000)
      settle_after(599_000)
      ControlledTaskStations.update(%{session: :unknown})
      settle_after(recheck_ms + 1_001)
      assert task_record(c, task_id)["status"] == "active"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "已停止当前任务",
                 "key" => "unknown-stopped-2",
                 "station_notice" => "stopped",
                 "answered_through_seq" => 1
               })

      ControlledTaskStations.update(%{
        session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
      })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_id)["status"] == "failed"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      run_receipts!(task_id)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
      assert tell_jobs(sent["id"]) == []
    end

    test "Station self-reviewing Task never freezes intermediate progress on :gone and delivers the final answer once :idle",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session: {:ok, %{state: :gone, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)

      {sent, task_id, view} =
        accept_station_request!(c, "Station gone job 3", "dev-gone-3")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Preliminary estimate 10. Still checking.",
                 "key" => "gone-progress-3",
                 "answered_through_seq" => 1
               })

      settle_after(61_000)
      assert task_record(c, task_id)["status"] == "active"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent["id"]) == []

      settle_after(660_000)
      assert task_record(c, task_id)["status"] == "active"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent["id"]) == []

      assert {:ok, %{"seq" => 3}} =
               SalixWeb.StationTasks.post(view, %{
                 "task" => task_id,
                 "session" => "ember:c-1",
                 "text" => "Verified answer 12.",
                 "key" => "gone-final-3",
                 "declared" => "all_done",
                 "answered_through_seq" => 1
               })

      ControlledTaskStations.update(%{
        session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
      })

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_id)["status"] == "ready_for_review"

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               3

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Verified answer 12."} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])
    end

    test "Station self-reviewing Task fails on idle last_turn_outcome :aborted/:failed when notice is dropped, keeps active on :none, and delivers final answer on reopen :completed",
         c do
      prev =
        ControlledTaskStations.configure(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session: {:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}}
        })

      on_exit(fn -> ControlledTaskStations.restore(prev) end)

      # Case 1 & 2: :aborted and :failed with dropped station notice -> failed, 0 replies; reopen -> :completed delivers final answer once.
      for {outcome, tag} <- [{:aborted, "aborted"}, {:failed, "failed"}] do
        ControlledTaskStations.update(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
          session: {:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}}
        })

        {sent, task_id, view} =
          accept_station_request!(c, "Dropped notice #{tag}", "dev-outcome-" <> tag)

        assert {:ok, %{"seq" => 2}} =
                 SalixWeb.StationTasks.post(view, %{
                   "task" => task_id,
                   "session" => "ember:c-1",
                   "text" => "Preliminary estimate 10. Still checking.",
                   "key" => "outcome-progress-" <> tag,
                   "answered_through_seq" => 1
                 })

        # Station stops/fails and its notice is dropped; task.status reports idle + outcome.
        ControlledTaskStations.update(%{
          session:
            {:ok,
             %{
               state: :idle,
               pending: 0,
               for_ms: 0,
               last_failure: nil,
               last_turn_outcome: outcome
             }}
        })

        settle_after(120_000)

        settle_until(fn ->
          task_record(c, task_id)["status"] in ["failed", "ready_for_review"]
        end)

        failed_rec = task_record(c, task_id)
        assert failed_rec["status"] == "failed"
        assert get_in(failed_rec, ["metadata", "task_request", "first_result_seq"]) == nil
        run_receipts!(task_id)
        assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
        assert tell_jobs(sent["id"]) == []

        # Owner sends a follow-up to reopen, Station finishes with :completed.
        ControlledTaskStations.update(%{
          standing: {:ok, %{place: :device, connected?: true, sent: 3, vm_status: nil}},
          session: {:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}}
        })

        assert {:ok, %{"seq" => 3}} =
                 SalixIM.ConversationServer.append_group_conversation_message(
                   c.group,
                   task_id,
                   %{
                     "actor_type" => "user",
                     "user_id" => c.owner.user["id"],
                     "content" => "Please retry",
                     "client_request_id" => "reopen-outcome-" <> tag <> "-" <> task_id
                   }
                 )

        settle_until(fn -> task_record(c, task_id)["status"] == "active" end)

        assert {:ok, %{"seq" => 4}} =
                 SalixWeb.StationTasks.post(view, %{
                   "task" => task_id,
                   "session" => "ember:c-1",
                   "text" => "Final answer 12.",
                   "key" => "outcome-final-" <> tag,
                   "declared" => "all_done",
                   "answered_through_seq" => 3
                 })

        ControlledTaskStations.update(%{
          session:
            {:ok,
             %{
               state: :idle,
               pending: 0,
               for_ms: 0,
               last_failure: nil,
               last_turn_outcome: :completed
             }}
        })

        settle_after(120_000)

        settle_until(fn ->
          task_record(c, task_id)["status"] in ["ready_for_review", "failed"]
        end)

        final_rec = task_record(c, task_id)
        assert final_rec["status"] == "ready_for_review"
        assert get_in(final_rec, ["metadata", "task_request", "first_result_seq"]) == 4
        run_receipts!(task_id)

        assert %{"sender_status" => "replied", "reply" => "Final answer 12."} =
                 sent_view(c, sent["id"])

        assert [_tell] = tell_jobs(sent["id"])
      end

      # Case 3: new station idle + last_turn_outcome: :none stays active and sends nothing.
      ControlledTaskStations.update(%{
        standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
        session:
          {:ok,
           %{state: :idle, pending: 0, for_ms: 0, last_failure: nil, last_turn_outcome: :none}}
      })

      {sent_none, task_none, view_none} =
        accept_station_request!(c, "Outcome none job", "dev-outcome-none")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view_none, %{
                 "task" => task_none,
                 "session" => "ember:c-1",
                 "text" => "Preliminary estimate 10. Still checking.",
                 "key" => "outcome-none-progress",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)
      assert task_record(c, task_none)["status"] == "active"

      assert get_in(task_record(c, task_none), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      assert tell_jobs(sent_none["id"]) == []

      # Case 4: legacy station omitting last_turn_outcome still freezes and replies once.
      ControlledTaskStations.update(%{
        standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
        session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
      })

      {sent_legacy, task_legacy, view_legacy} =
        accept_station_request!(c, "Legacy outcome job", "dev-outcome-legacy")

      assert {:ok, %{"seq" => 2}} =
               SalixWeb.StationTasks.post(view_legacy, %{
                 "task" => task_legacy,
                 "session" => "ember:c-1",
                 "text" => "Legacy final answer 12.",
                 "key" => "outcome-legacy-final",
                 "declared" => "all_done",
                 "answered_through_seq" => 1
               })

      settle_after(120_000)

      settle_until(fn ->
        task_record(c, task_legacy)["status"] in ["ready_for_review", "failed"]
      end)

      assert task_record(c, task_legacy)["status"] == "ready_for_review"
      run_receipts!(task_legacy)

      assert %{"sender_status" => "replied", "reply" => "Legacy final answer 12."} =
               sent_view(c, sent_legacy["id"])

      assert [_tell] = tell_jobs(sent_legacy["id"])
    end

    test "a pre-binding finished Task whose observer enqueue fails keeps task_status nil and self-heals on backfill",
         c do
      SystemsRuntime.put_env(:comma_core, :salix_client, FinishedBeforeBound)
      prev_observer = SystemsRuntime.get_env(:salix_im, :task_status_observer)
      SystemsRuntime.put_env(:salix_im, :task_status_observer, FailingObserver)

      on_exit(fn ->
        SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
        SystemsRuntime.put_env(:salix_im, :task_status_observer, prev_observer)
      end)

      RequestWorker.answer("Finish before bind", nil)
      sent = ask!(c, %{}, "Finish before bind")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
      SystemsRuntime.put_env(:salix_im, :task_status_observer, prev_observer)

      # Enqueue failed, so task_status stayed nil for backfill to self-heal.
      assert %{task_status: nil, task_reply: nil} =
               Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])

      assert :ok =
               CommaWeb.TaskRequestReceipts.perform(%Oban.Job{
                 args: %{"group_id" => c.group, "task_id" => task_id, "backfill" => true}
               })

      assert %{"sender_status" => "replied", "reply" => "Done early."} =
               sent_view(c, sent["id"])
    end

    test "a request the sender cancelled while its result went back gets no reply; one replied before keeps it",
         c do
      RequestWorker.answer("Price the venue", "The venue is $900.")
      sent = ask!(c, %{}, "Price the venue")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)

      # The check read the request before the sender cancelled it.
      read = Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])

      req(c.sender, :patch, "/v1/comma/sent-task-requests/#{sent["id"]}",
        json: %{"action" => "cancel"}
      )
      |> expect_status(200)

      task = %{"conversation_id" => task_id, "status" => "ready_for_review"}

      assert {:error, :cancelled} =
               Comma.TaskRequests.record_report(read, c.group, task, "The venue is $900.")

      # An organization's request takes no draft once cancelled either.
      assert {:error, :cancelled} =
               Comma.TaskRequests.record_cft_draft(read, c.group, task, "The venue is $900.")

      assert {:error, :cancelled} =
               CommaWeb.TaskRequestReceipts.report(
                 sent["id"],
                 c.group,
                 task,
                 "The venue is $900."
               )

      run_receipts!(task_id)

      assert %{task_reply: nil, reported_at: nil, cft_reply_status: nil} =
               Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])

      assert %{"reply" => nil} = sent_view(c, sent["id"])
      assert tell_jobs(sent["id"]) == []

      # Replied first, then cancelled: the reply stays the sender's.
      RequestWorker.answer("Book the venue", "Booked for Friday.")
      replied = ask!(c, %{}, "Book the venue")

      assert %{"task" => %{"id" => booked}} =
               req(c.owner, :post, "#{c.incoming}/#{replied["id"]}/accept") |> expect_status(200)

      in_review!(c, booked)

      req(c.sender, :patch, "/v1/comma/sent-task-requests/#{replied["id"]}",
        json: %{"action" => "cancel"}
      )
      |> expect_status(200)

      assert %{"sender_status" => "cancelled", "reply" => "Booked for Friday."} =
               sent_view(c, replied["id"])
    end

    test "a Task that finished before its request was bound to it still sends its result", c do
      SystemsRuntime.put_env(:comma_core, :salix_client, FinishedBeforeBound)
      on_exit(fn -> SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient) end)
      # The result is already in the Task; its Worker's own turn adds nothing.
      RequestWorker.answer("Answer quickly", nil)
      sent = ask!(c, %{}, "Answer quickly")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Done early."} = sent_view(c, sent["id"])
    end

    test "a request the sender cancelled gets no reply", c do
      RequestWorker.answer("Plan the trip", "Day 1: Kyoto.")
      sent = ask!(c, %{}, "Plan the trip")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      req(c.sender, :patch, "/v1/comma/sent-task-requests/#{sent["id"]}",
        json: %{"action" => "cancel"}
      )
      |> expect_status(200)

      in_review!(c, task_id)

      assert %{task_reply: nil, reported_at: nil, sender_status: "cancelled"} =
               Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])

      assert tell_jobs(sent["id"]) == []
      router_kept_out!(c, task_id)
    end

    test "RequestWorker.watch_router/1 detects a real owner Router turn for accepted_as: router",
         c do
      sent = ask!(c, %{}, "Route through Router")

      assert %{"status" => "accepted"} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept",
                 json: %{"to" => "router"}
               )
               |> expect_status(200)

      settle()
      assert_received :router_asked
    end
  end
end
