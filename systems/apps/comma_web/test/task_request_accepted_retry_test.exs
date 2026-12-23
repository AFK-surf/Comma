defmodule CommaWeb.TaskRequestAcceptedRetryTest do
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
    DelayedAgentDelivery
  }

  setup do: setup_task_request!()

  describe "a request the owner accepted as a Task" do
    setup do: setup_accepted_task_request!()

    test "a new delegation after worker_task_failure clears the stale failure so round 2 enters review instead of failing",
         c do
      parent = self()

      RequestWorker.answer("Start task", "Initial progress.", fn tid ->
        {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(c.group, tid)
        {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
        :ok = :sys.suspend(watch)
        send(parent, {:watch_suspended, watch})
      end)

      sent = ask!(c, %{}, "Start task")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      settle_until(fn ->
        is_integer(
          get_in(task_record(c, task_id), ["metadata", "task_request", "pending_result_seq"])
        )
      end)

      assert_received {:watch_suspended, watch}
      on_exit(fn -> if Process.alive?(watch), do: :sys.resume(watch) end)

      record = task_record(c, task_id)
      worker_agent_id = record["task_worker_agent_id"]

      assert {:ok, %{"seq" => failure_seq}} =
               SalixIM.ConversationServer.append_group_conversation_agent_message(
                 c.group,
                 task_id,
                 worker_agent_id,
                 %{
                   "content" => "Worker stopped due to runtime failure.",
                   "metadata" => %{"worker_task_failure" => true},
                   "client_request_id" => "stale-failure-before-redelegate-" <> task_id
                 }
               )

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "pending_interruption"]) ==
               %{"reason" => "worker_task_failure", "seq" => failure_seq}

      # Owner immediately sends a new delegation, clearing the stale failure; Worker answers in round 2.
      RequestWorker.answer("Try another approach", "Fresh round 2 answer.")

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Try another approach",
                   "client_request_id" => "redelegate-after-failure-" <> task_id
                 }
               )

      :ok = :sys.resume(watch)
      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_id)["status"] == "ready_for_review"

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Fresh round 2 answer."} =
               sent_view(c, sent["id"])
    end

    test "a retry appended during handle_timeout after a stale rate_limited activity is not killed by the old error",
         c do
      # Case 1: owner retries after `SessionActivity.get/2` returns old `error(rate_limited)`
      # inside `handle_timeout` (before `read_timeout_messages`). The Task must NOT fail;
      # the retry runs and delivers "The correct total is 12." once.
      RequestWorker.answer("Retry computing total", "The correct total is 12.")
      RequestWorker.answer("Compute total", nil)
      sent = ask!(c, %{}, "Compute total")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      settle()
      {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(c.group, task_id)
      {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
      watch_state = :sys.get_state(watch, :infinity)
      [{worker_agent_id, session_id}] = Map.keys(watch_state.workers)

      now_ms = SystemsClock.system_time(:millisecond)

      stale_activity = %{
        "state" => "error",
        "version" => "rate-limited-split-v1",
        "issue" => "rate_limited",
        "updated_at" => now_ms
      }

      prev_mod =
        SplitSnapshotSessionActivity.configure(%{
          agent_id: worker_agent_id,
          session_id: session_id,
          activity: stale_activity,
          trigger_on_call: 2,
          on_trigger: fn ->
            {:ok, _} =
              SalixIM.ConversationServer.append_group_conversation_message(
                c.group,
                task_id,
                %{
                  "actor_type" => "user",
                  "user_id" => c.owner.user["id"],
                  "content" => "Retry computing total",
                  "client_request_id" => "split-snapshot-retry-" <> task_id
                }
              )
          end
        })

      on_exit(fn -> SplitSnapshotSessionActivity.restore(prev_mod) end)

      send(watch, {:session_activity_updated, worker_agent_id, session_id})
      settle()

      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_id)["status"] == "ready_for_review"

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "The correct total is 12."} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])

      # Case 2 (control): same `error(rate_limited)` with NO retry fails the Task.
      RequestWorker.answer("Compute total no retry", nil)
      sent_fail = ask!(c, %{}, "Compute total no retry")

      assert %{"task" => %{"id" => fail_task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent_fail["id"]}/accept")
               |> expect_status(200)

      settle()
      {:ok, fail_owner} = SalixIM.ConversationPlacement.ensure_started(c.group, fail_task_id)
      {:ok, fail_watch} = SalixIM.ConversationActor.task_worker_watch(fail_owner)
      fail_watch_state = :sys.get_state(fail_watch, :infinity)
      [{fail_agent_id, fail_session_id}] = Map.keys(fail_watch_state.workers)

      now_ms2 = SystemsClock.system_time(:millisecond)

      control_activity = %{
        "state" => "error",
        "version" => "rate-limited-control-v1",
        "issue" => "rate_limited",
        "updated_at" => now_ms2
      }

      prev_mod2 =
        SplitSnapshotSessionActivity.configure(%{
          agent_id: fail_agent_id,
          session_id: fail_session_id,
          activity: control_activity,
          trigger_on_call: 99
        })

      on_exit(fn -> SplitSnapshotSessionActivity.restore(prev_mod2) end)

      send(fail_watch, {:session_activity_updated, fail_agent_id, fail_session_id})
      settle()

      settle_after(120_000)

      settle_until(fn ->
        task_record(c, fail_task_id)["status"] in ["ready_for_review", "failed"]
      end)

      SplitSnapshotSessionActivity.restore(prev_mod2)
      assert task_record(c, fail_task_id)["status"] == "failed"

      run_receipts!(fail_task_id)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent_fail["id"])
    end

    test "a retry appended 100ms before the 60s rate_limited timer expires with delayed worker delivery is not killed by the old error",
         c do
      RequestWorker.answer("Retry 100ms before expiry", "The delayed total is 42.")
      RequestWorker.answer("Compute delayed total", nil)
      sent = ask!(c, %{}, "Compute delayed total")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      settle()
      {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(c.group, task_id)
      {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
      watch_state = :sys.get_state(watch, :infinity)
      [{worker_agent_id, session_id}] = Map.keys(watch_state.workers)
      worker_pid = watch_state.workers[{worker_agent_id, session_id}].participant_id

      now_ms = SystemsClock.system_time(:millisecond)

      stale_activity = %{
        "state" => "error",
        "version" => "rate-limited-100ms-v1",
        "issue" => "rate_limited",
        "updated_at" => now_ms,
        "_conversation_sources" => %{
          worker_pid => %{"conversation_id" => task_id, "seq" => 1}
        }
      }

      prev_activity =
        SplitSnapshotSessionActivity.configure(%{
          agent_id: worker_agent_id,
          session_id: session_id,
          activity: stale_activity,
          trigger_on_call: 999
        })

      on_exit(fn -> SplitSnapshotSessionActivity.restore(prev_activity) end)

      send(watch, {:session_activity_updated, worker_agent_id, session_id})
      settle()

      # 100ms before the 60s grace timer expires, owner retries while worker delivery is delayed 150ms.
      settle_after(59_900)
      prev_delivery = DelayedAgentDelivery.hold(worker_agent_id)
      on_exit(fn -> DelayedAgentDelivery.restore(prev_delivery) end)

      assert {:ok, %{"seq" => 2}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Retry 100ms before expiry",
                   "client_request_id" => "delayed-100ms-retry-" <> task_id
                 }
               )

      # Advance 150ms: the old 60s timer fires at +100ms while worker still has v1 (consumed_seq=1 < 2).
      settle_after(150)
      assert task_record(c, task_id)["status"] == "active"

      # Release delayed delivery: worker consumes seq=2 and writes the correct answer.
      SplitSnapshotSessionActivity.restore(prev_activity)
      DelayedAgentDelivery.release!()
      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_id)["status"] == "ready_for_review"

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "The delayed total is 42."} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])
    end

    test "a delayed retry across retry_later (2100ms) and a watch restart seeing stale rate_limited activity are not killed by the old error",
         c do
      # Subcase A: split snapshot triggers retry_later (+2000ms), and worker delivery is delayed 2100ms.
      RequestWorker.answer("Retry across retry_later", "The 2100ms delayed answer is 99.")
      RequestWorker.answer("Compute 2100ms delayed total", nil)
      sent_a = ask!(c, %{}, "Compute 2100ms delayed total")

      assert %{"task" => %{"id" => task_a}} =
               req(c.owner, :post, "#{c.incoming}/#{sent_a["id"]}/accept") |> expect_status(200)

      settle()
      {:ok, owner_a} = SalixIM.ConversationPlacement.ensure_started(c.group, task_a)
      {:ok, watch_a} = SalixIM.ConversationActor.task_worker_watch(owner_a)
      watch_state_a = :sys.get_state(watch_a, :infinity)
      [{worker_agent_a, session_a}] = Map.keys(watch_state_a.workers)
      worker_pid_a = watch_state_a.workers[{worker_agent_a, session_a}].participant_id

      now_ms_a = SystemsClock.system_time(:millisecond)

      stale_a = %{
        "state" => "error",
        "version" => "rate-limited-2100ms-v1",
        "issue" => "rate_limited",
        "updated_at" => now_ms_a,
        "_conversation_sources" => %{
          worker_pid_a => %{"conversation_id" => task_a, "seq" => 1}
        }
      }

      prev_delivery_a = DelayedAgentDelivery.hold(worker_agent_a)
      on_exit(fn -> DelayedAgentDelivery.restore(prev_delivery_a) end)

      prev_activity_a =
        SplitSnapshotSessionActivity.configure(%{
          agent_id: worker_agent_a,
          session_id: session_a,
          activity: stale_a,
          trigger_on_call: 2,
          keep_after_trigger: true,
          on_trigger: fn ->
            {:ok, _} =
              SalixIM.ConversationServer.append_group_conversation_message(
                c.group,
                task_a,
                %{
                  "actor_type" => "user",
                  "user_id" => c.owner.user["id"],
                  "content" => "Retry across retry_later",
                  "client_request_id" => "delayed-2100ms-retry-" <> task_a
                }
              )
          end
        })

      on_exit(fn -> SplitSnapshotSessionActivity.restore(prev_activity_a) end)

      send(watch_a, {:session_activity_updated, worker_agent_a, session_a})
      settle()

      # Advance 60s (handle_timeout sees split snapshot -> schedules retry_later at +2000ms),
      # then advance 2100ms so retry_later fires while delivery is still held (conv_tail==msg_tail==2).
      settle_after(60_000)
      settle_after(2_100)
      assert task_record(c, task_a)["status"] == "active"

      SplitSnapshotSessionActivity.restore(prev_activity_a)
      DelayedAgentDelivery.release!()
      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_a)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_a)["status"] == "ready_for_review"

      run_receipts!(task_a)

      assert %{"sender_status" => "replied", "reply" => "The 2100ms delayed answer is 99."} =
               sent_view(c, sent_a["id"])

      assert [_tell] = tell_jobs(sent_a["id"])

      # Subcase B: Watch restarts/reconciles AFTER retry seq=2 while SessionActivity is still old v1
      # with consumed_seq=1 < epoch=2 (Fence B protects even when observed_epoch starts at 2).
      RequestWorker.answer("Retry before watch restart", "Recovered after watch restart.")
      RequestWorker.answer("Compute watch restart total", nil)
      sent_b = ask!(c, %{}, "Compute watch restart total")

      assert %{"task" => %{"id" => task_b}} =
               req(c.owner, :post, "#{c.incoming}/#{sent_b["id"]}/accept") |> expect_status(200)

      settle()
      {:ok, owner_b} = SalixIM.ConversationPlacement.ensure_started(c.group, task_b)
      {:ok, watch_b} = SalixIM.ConversationActor.task_worker_watch(owner_b)
      watch_state_b = :sys.get_state(watch_b, :infinity)
      [{worker_agent_b, session_b}] = Map.keys(watch_state_b.workers)
      worker_pid_b = watch_state_b.workers[{worker_agent_b, session_b}].participant_id

      prev_delivery_b = DelayedAgentDelivery.hold(worker_agent_b)
      on_exit(fn -> DelayedAgentDelivery.restore(prev_delivery_b) end)

      now_ms_b = SystemsClock.system_time(:millisecond)

      stale_b = %{
        "state" => "error",
        "version" => "rate-limited-restart-v1",
        "issue" => "rate_limited",
        "updated_at" => now_ms_b - 60_000,
        "_conversation_sources" => %{
          worker_pid_b => %{"conversation_id" => task_b, "seq" => 1}
        }
      }

      prev_activity_b =
        SplitSnapshotSessionActivity.configure(%{
          agent_id: worker_agent_b,
          session_id: session_b,
          activity: stale_b,
          trigger_on_call: 999
        })

      on_exit(fn -> SplitSnapshotSessionActivity.restore(prev_activity_b) end)

      assert {:ok, %{"seq" => 2}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_b,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Retry before watch restart",
                   "client_request_id" => "watch-restart-retry-" <> task_b
                 }
               )

      # Restart watch (and its owner) so a fresh Watch reconciles at epoch=2 while seeing stale v1.
      Process.exit(watch_b, :kill)
      settle()
      {:ok, _restarted_owner} = SalixIM.ConversationPlacement.ensure_started(c.group, task_b)
      settle_after(5_000)

      assert task_record(c, task_b)["status"] == "active"

      SplitSnapshotSessionActivity.restore(prev_activity_b)
      DelayedAgentDelivery.release!()
      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_b)["status"] in ["ready_for_review", "failed"] end)
      assert task_record(c, task_b)["status"] == "ready_for_review"

      run_receipts!(task_b)

      assert %{"sender_status" => "replied", "reply" => "Recovered after watch restart."} =
               sent_view(c, sent_b["id"])

      assert [_tell] = tell_jobs(sent_b["id"])
    end

    test "a late worker_task_failure from activation 1 after owner retry seq=2 does not kill epoch 2",
         c do
      prev_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      on_exit(fn -> DelayedAgentDelivery.restore(prev_delivery) end)

      RequestWorker.answer("Retry after late stall", "Correct total 12.")

      RequestWorker.answer("Stall while owner retries", :stall, fn task_id ->
        worker_agent_id = task_record(c, task_id)["task_worker_agent_id"]
        DelayedAgentDelivery.hold(worker_agent_id)

        assert {:ok, %{"seq" => 2}} =
                 SalixIM.ConversationServer.append_group_conversation_message(
                   c.group,
                   task_id,
                   %{
                     "actor_type" => "user",
                     "user_id" => c.owner.user["id"],
                     "content" => "Retry after late stall",
                     "client_request_id" => "late-stall-retry-" <> task_id
                   }
                 )
      end)

      sent = ask!(c, %{}, "Stall while owner retries")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      # Wait for activation 1's late failure report (seq=3) and stop, then advance past watch grace (61s).
      settle()
      settle_after(61_000)

      {:ok, messages_before_release} =
        SalixIM.Conversations.list_group_conversation_messages(c.group, task_id, limit: 20)

      assert Enum.any?(
               messages_before_release,
               &(&1["seq"] == 3 and get_in(&1, ["metadata", "worker_task_failure"]) == true)
             )

      assert task_record(c, task_id)["status"] == "active"

      # Release delayed delivery: epoch 2 runs and publishes the correct answer at seq=4.
      DelayedAgentDelivery.release!()
      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["ready_for_review", "failed"] end)

      final_record = task_record(c, task_id)
      assert final_record["status"] == "ready_for_review"
      assert get_in(final_record, ["metadata", "task_request", "first_result_seq"]) == 4

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Correct total 12."} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])
    end

    test "a late superseded reply from activation 1 after owner retry seq=2 is ignored for epoch 2",
         c do
      prev_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      on_exit(fn -> DelayedAgentDelivery.restore(prev_delivery) end)

      # Subcase A: delayed delivery (61s) — late seq=3 reply must not enter review or freeze first_result_seq.
      RequestWorker.answer("Retry superseded delayed", "Correct total 12.")

      RequestWorker.answer("Compute superseded delayed", "Superseded total 10.", fn task_id ->
        worker_agent_id = task_record(c, task_id)["task_worker_agent_id"]
        DelayedAgentDelivery.hold(worker_agent_id)

        assert {:ok, %{"seq" => 2}} =
                 SalixIM.ConversationServer.append_group_conversation_message(
                   c.group,
                   task_id,
                   %{
                     "actor_type" => "user",
                     "user_id" => c.owner.user["id"],
                     "content" => "Retry superseded delayed",
                     "client_request_id" => "late-reply-delayed-" <> task_id
                   }
                 )
      end)

      sent_a = ask!(c, %{}, "Compute superseded delayed")

      assert %{"task" => %{"id" => task_a}} =
               req(c.owner, :post, "#{c.incoming}/#{sent_a["id"]}/accept") |> expect_status(200)

      settle()
      settle_after(61_000)
      assert task_record(c, task_a)["status"] == "active"

      DelayedAgentDelivery.release!()
      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_a)["status"] in ["ready_for_review", "failed"] end)

      final_a = task_record(c, task_a)
      assert final_a["status"] == "ready_for_review"
      assert get_in(final_a, ["metadata", "task_request", "first_result_seq"]) == 4

      run_receipts!(task_a)

      assert %{"sender_status" => "replied", "reply" => "Correct total 12."} =
               sent_view(c, sent_a["id"])

      assert [_tell] = tell_jobs(sent_a["id"])

      # Subcase B (control): immediate delivery without holding — also delivers only "Correct total 12.".
      RequestWorker.answer("Retry superseded immediate", "Correct total 12.")

      RequestWorker.answer("Compute superseded immediate", "Superseded total 10.", fn task_id ->
        assert {:ok, %{"seq" => 2}} =
                 SalixIM.ConversationServer.append_group_conversation_message(
                   c.group,
                   task_id,
                   %{
                     "actor_type" => "user",
                     "user_id" => c.owner.user["id"],
                     "content" => "Retry superseded immediate",
                     "client_request_id" => "late-reply-immediate-" <> task_id
                   }
                 )
      end)

      sent_b = ask!(c, %{}, "Compute superseded immediate")

      assert %{"task" => %{"id" => task_b}} =
               req(c.owner, :post, "#{c.incoming}/#{sent_b["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_b)["status"] in ["ready_for_review", "failed"] end)

      final_b = task_record(c, task_b)
      assert final_b["status"] == "ready_for_review"
      assert get_in(final_b, ["metadata", "task_request", "first_result_seq"]) == 4

      run_receipts!(task_b)

      assert %{"sender_status" => "replied", "reply" => "Correct total 12."} =
               sent_view(c, sent_b["id"])

      assert [_tell] = tell_jobs(sent_b["id"])
    end

    test "when activation 1 writes a late superseded reply and epoch 2 ends with no_reply, the Task fails and never sends the old reply",
         c do
      RequestWorker.answer("Retry adjusted total", nil)

      RequestWorker.answer("Compute adjusted total", "Superseded total 10.", fn task_id ->
        assert {:ok, %{"seq" => 2}} =
                 SalixIM.ConversationServer.append_group_conversation_message(
                   c.group,
                   task_id,
                   %{
                     "actor_type" => "user",
                     "user_id" => c.owner.user["id"],
                     "content" => "Retry adjusted total",
                     "client_request_id" => "late-reply-no-reply-" <> task_id
                   }
                 )
      end)

      sent = ask!(c, %{}, "Compute adjusted total")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(600_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["failed", "ready_for_review"] end)

      final_record = task_record(c, task_id)
      assert final_record["status"] == "failed"
      assert get_in(final_record, ["metadata", "task_request", "first_result_seq"]) == nil

      run_receipts!(task_id)

      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
      assert tell_jobs(sent["id"]) == []
    end
  end
end
