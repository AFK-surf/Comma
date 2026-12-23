defmodule CommaWeb.TaskRequestAcceptedTest do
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
    UnreadableMessages,
    ScriptedMessages,
    FailingObserver
  }

  setup do: setup_task_request!()

  describe "a request the owner accepted as a Task" do
    setup do: setup_accepted_task_request!()

    test "its Worker's result goes straight back to the sender, never through the owner's Router; asked for more, nothing goes twice",
         c do
      RequestWorker.answer("Summarize the Q3 numbers", "Q3 revenue was $4M.")
      sent = ask!(c, %{}, "Summarize the Q3 numbers")
      :ok = Comma.TaskRequests.subscribe_sent(c.sender.user)

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      # The Worker's reply goes directly to the sender, never through the Router.
      in_review!(c, task_id)

      sender_id = c.sender.user["id"]
      assert_received {:sent_task_requests_changed, ^sender_id}

      assert %{task_reply: "Q3 revenue was $4M.", reported_at: %DateTime{}} =
               Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])

      assert %{"sender_status" => "replied", "reply" => "Q3 revenue was $4M."} =
               sent_view(c, sent["id"])

      assert [_tell] = tell_jobs(sent["id"])
      run_tell()
      assert [_told] = sender_router_told(c, sent["id"])
      router_kept_out!(c, task_id)

      # The owner asks the Worker for more: the reply already went, so nothing goes again.
      RequestWorker.answer("Add the margin too", "Q3 revenue was $4M at a 31% margin.")
      follow_up!(c, task_id, "Add the margin too")
      in_review!(c, task_id)

      assert %{task_reply: "Q3 revenue was $4M."} =
               Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])

      assert [_one] = tell_jobs(sent["id"])
      assert [_once] = sender_router_told(c, sent["id"])
      router_kept_out!(c, task_id)
    end

    test "a Worker that stops without a result fails the Task, and nothing goes to the sender",
         c do
      RequestWorker.answer("Book the room", nil)
      sent = ask!(c, %{}, "Book the room")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(600_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "failed" end)
      assert task_record(c, task_id)["status"] == "failed"
      run_receipts!(task_id)

      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
      assert tell_jobs(sent["id"]) == []
      router_kept_out!(c, task_id)
    end

    test "a Worker the runtime stops posts its failure report, which never goes back: the Task fails",
         c do
      RequestWorker.answer("Draft the memo", :stall)
      sent = ask!(c, %{}, "Draft the memo")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(600_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["failed", "ready_for_review"] end)

      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(c.group, task_id, limit: 50)

      assert Enum.any?(messages, &(get_in(&1, ["metadata", "worker_task_failure"]) == true))
      assert task_record(c, task_id)["status"] == "failed"
      run_receipts!(task_id)

      # Even read as a result, the failure report is no reply.
      take_receipt!(c.group, task_id)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
      assert tell_jobs(sent["id"]) == []
      router_kept_out!(c, task_id)
    end

    test "a result that could not be read is read again before it goes back", c do
      RequestWorker.answer("Count the tickets", "17 open tickets.")
      sent = ask!(c, %{}, "Count the tickets")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)
      jobs = all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id})
      assert jobs != []

      # Salix cannot be read now: the check fails, so Oban runs it again.
      SystemsRuntime.put_env(:comma_core, :salix_client, UnreadableMessages)

      results =
        try do
          for job <- jobs, do: perform_job(CommaWeb.TaskRequestReceipts, job.args)
        after
          SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
        end

      assert Enum.any?(results, &match?({:error, {:task_request_result, :timeout}}, &1))
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])

      for job <- jobs,
          do: assert(:ok = perform_job(CommaWeb.TaskRequestReceipts, job.args, attempt: 2))

      assert %{"sender_status" => "replied", "reply" => "17 open tickets."} =
               sent_view(c, sent["id"])
    end

    test "a result of files alone tells the sender the Task finished with files they cannot see",
         c do
      sent = ask!(c, %{}, "Draw the chart")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      settle()
      :ok = files_only!(c.group, task_id)

      if task_record(c, task_id)["status"] != "ready_for_review" do
        assert {:ok, _} =
                 SalixIM.Provider.call_api(
                   c.scope["router_agent_id"],
                   "internal",
                   "internal.update_conversation",
                   %{
                     "connect_id" => "internal",
                     "params" => %{"conversation_id" => task_id, "status" => "ready_for_review"}
                   }
                 )

        settle()
      end

      take_receipt!(c.group, task_id)

      assert %{"sender_status" => "replied", "reply" => reply} = sent_view(c, sent["id"])
      assert reply =~ "file attachments only"
      refute reply =~ "chart"
      assert [_tell] = tell_jobs(sent["id"])
      router_kept_out!(c, task_id)
    end

    test "what the Worker wrote before the runtime's report that it stopped never goes back",
         c do
      sent = ask!(c, %{}, "Audit the vendors")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      settle()
      task = task_record(c, task_id)

      for {text, metadata} <- [
            {"Half of the vendors are checked.", %{}},
            {"The Worker stopped without a result.", %{"worker_task_failure" => true}}
          ] do
        assert {:ok, _} =
                 SalixIM.ConversationServer.append_group_conversation_agent_message(
                   c.group,
                   task_id,
                   task["task_worker_agent_id"],
                   %{
                     "content" => text,
                     "metadata" => metadata,
                     "client_request_id" => "audit-" <> text
                   }
                 )
      end

      # Even read as a finished Task, nothing goes to the sender.
      assert {:ok, _} =
               SalixIM.Provider.call_api(
                 c.scope["router_agent_id"],
                 "internal",
                 "internal.update_conversation",
                 %{
                   "connect_id" => "internal",
                   "params" => %{"conversation_id" => task_id, "status" => "ready_for_review"}
                 }
               )

      settle()
      take_receipt!(c.group, task_id)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
      assert tell_jobs(sent["id"]) == []
    end

    test "the Task's reply is its latest words, past notices and milestones, read back a page at a time",
         c do
      sent = ask!(c, %{}, "Find the quote")

      assert %{"task" => %{"id" => _task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      request = Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])
      SystemsRuntime.put_env(:comma_core, :salix_client, ScriptedMessages)
      SystemsRuntime.put_env(:comma_web, :test_pid, self())

      on_exit(fn ->
        SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
        SystemsRuntime.delete_env(:comma_web, :test_task_messages)
        SystemsRuntime.delete_env(:comma_web, :test_pid)
      end)

      read = fn messages ->
        SystemsRuntime.put_env(:comma_web, :test_task_messages, messages)
        tail = messages |> Enum.map(& &1["seq"]) |> Enum.max()
        Comma.TaskRequests.latest_task_reply(request, %{"message_tail_seq" => tail})
      end

      milestone = [%{"type" => "milestone", "title" => "Checked a vendor"}]

      # A result followed by 60 milestones and a sandbox notice: found on an earlier page.
      messages =
        [agent_said(1, "The quote is $1,200.")] ++
          for(seq <- 2..61, do: agent_said(seq, milestone)) ++
          [agent_said(62, "The sandbox was remade.", %{"kind" => "sandbox_notice"})]

      assert {:ok, %{content: "The quote is $1,200.", seq: 1}} = read.(messages)
      assert_received {:page_read, 12}
      assert_received {:page_read, 0}

      # Progress, then the runtime's report that the Worker stopped: no reply at all.
      assert {:ok, nil} =
               read.([
                 agent_said(1, "Half of it is done."),
                 agent_said(2, "The Worker stopped.", %{"worker_task_failure" => true}),
                 agent_said(3, "The Cloud VM moved.", %{"kind" => "cloud_vm_notice"})
               ])

      # Progress, then Salix's notice that the sandbox failed for good: no reply either.
      assert {:ok, nil} =
               read.([
                 agent_said(1, "Half of it is done."),
                 agent_said(2, "The sandbox failed.", %{
                   "kind" => "sandbox_notice",
                   "sandbox_interruption" => "sandbox_failed"
                 })
               ])

      # A Task of more Messages than are read back has no reply past them without result_seq.
      far = [agent_said(1, "Long ago.")] ++ for(seq <- 2..600, do: agent_said(seq, milestone))
      assert {:ok, nil} = read.(far)

      # With first_result_seq recorded, 501+ milestones never hide the result.
      assert {:ok, %{content: "Long ago.", seq: 1}} =
               Comma.TaskRequests.latest_task_reply(
                 request,
                 %{
                   "message_tail_seq" => 600,
                   "metadata" => %{"task_request" => %{"first_result_seq" => 1}}
                 }
               )

      # through_seq bounds the read strictly so a reopened round's later progress never replaces A.
      reopened_messages = [
        %{
          "seq" => 1,
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "Find the quote"}],
          "metadata" => %{}
        },
        agent_said(2, "Answer A."),
        %{
          "seq" => 3,
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "Wait, check one more thing"}],
          "metadata" => %{}
        },
        agent_said(4, "Progress B.")
      ]

      SystemsRuntime.put_env(:comma_web, :test_task_messages, reopened_messages)

      assert {:ok, %{content: "Answer A.", seq: 2}} =
               Comma.TaskRequests.latest_task_reply(
                 request,
                 %{"message_tail_seq" => 4},
                 through_seq: 2
               )

      # Even if a later record carried a newer first_result_seq, an earlier
      # snapshot (no opts[:result_seq], through_seq: 2) must not jump past through_seq.
      assert {:ok, %{content: "Answer A.", seq: 2}} =
               Comma.TaskRequests.latest_task_reply(
                 request,
                 %{
                   "message_tail_seq" => 4,
                   "metadata" => %{"task_request" => %{"first_result_seq" => 4}}
                 },
                 through_seq: 2
               )
    end

    test "reopening a Task before its ready_for_review receipt runs still sends the completed reply A",
         c do
      RequestWorker.answer("Check the price", "Price is $100.")
      sent = ask!(c, %{}, "Check the price")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)

      # Owner immediately reopens the Task with a follow-up before the Oban receipt job runs,
      # and the Worker posts progress B while the reopened round is still active.
      {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(c.group, task_id)
      {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
      :ok = :sys.suspend(watch)
      on_exit(fn -> if Process.alive?(watch), do: :sys.resume(watch) end)

      RequestWorker.answer("Also check shipping", "Checking shipping now...")

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Also check shipping",
                   "client_request_id" => "reopen-before-receipt-" <> task_id
                 }
               )

      settle_until(fn -> task_record(c, task_id)["status"] == "active" end)
      settle()

      # Now drain the queued receipt jobs (including the ready_for_review job from round 1).
      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Price is $100."} =
               sent_view(c, sent["id"])

      assert %{task_status: "active"} = Comma.Repo.get!(Comma.Data.TaskRequest, sent["id"])
      :ok = :sys.resume(watch)
    end

    test "out-of-order Oban receipts across a reopened round still send the immutable first-round reply",
         c do
      RequestWorker.answer("Check the price", "Price is $100.")
      sent = ask!(c, %{}, "Check the price")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)

      round1_record = task_record(c, task_id)
      first_result_seq = get_in(round1_record, ["metadata", "task_request", "first_result_seq"])
      assert is_integer(first_result_seq) and first_result_seq > 0

      round1_jobs =
        all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id})

      round1_review_job =
        Enum.find(round1_jobs, &(&1.args["status"] == "ready_for_review"))

      assert round1_review_job != nil
      assert round1_review_job.args["result_seq"] == first_result_seq

      # Owner reopens the Task and round 2 also finishes into ready_for_review before any Oban job runs.
      RequestWorker.answer("Also check shipping", "Checking shipping now...")

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Also check shipping",
                   "client_request_id" => "reopen-out-of-order-" <> task_id
                 }
               )

      settle_until(fn ->
        record = task_record(c, task_id)

        record["status"] == "ready_for_review" and
          Enum.count(
            all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id}),
            &(&1.args["status"] == "ready_for_review")
          ) >= 2
      end)

      # Immutable first_result_seq is never overwritten by round 2.
      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               first_result_seq

      all_jobs =
        all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id})

      round2_review_job =
        all_jobs
        |> Enum.filter(&(&1.args["status"] == "ready_for_review"))
        |> Enum.max_by(&(&1.args["version"] || 0))

      assert round2_review_job.args["version"] > round1_review_job.args["version"]
      assert round2_review_job.args["result_seq"] == first_result_seq

      # Execute round 2 receipt BEFORE round 1 receipt (out-of-order queue concurrency).
      assert :ok = perform_job(CommaWeb.TaskRequestReceipts, round2_review_job.args)
      assert :ok = perform_job(CommaWeb.TaskRequestReceipts, round1_review_job.args)

      assert %{"sender_status" => "replied", "reply" => "Price is $100."} =
               sent_view(c, sent["id"])
    end

    test "Salix Worker normal stop freezes first_result_seq immediately so an immediate owner follow-up does not overwrite the sender reply",
         c do
      RequestWorker.answer("Package the Lite folder", "Zipped ~/Desktop/Lite.")
      sent = ask!(c, %{}, "Package the Lite folder")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      # Without waiting 60s grace, normal stop with a pending result freezes first_result_seq at once.
      settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)

      round1_seq =
        get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"])

      assert is_integer(round1_seq) and round1_seq > 0

      # Owner immediately chats privately with their Worker inside the Task.
      RequestWorker.answer(
        "How do I turn off remote access?",
        "Disconnect this computer in Settings."
      )

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "How do I turn off remote access?",
                   "client_request_id" => "immediate-private-followup-" <> task_id
                 }
               )

      settle_until(fn ->
        record = task_record(c, task_id)

        record["status"] == "ready_for_review" and
          (record["message_tail_seq"] || 0) >= round1_seq + 2
      end)

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               round1_seq

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Zipped ~/Desktop/Lite."} =
               sent_view(c, sent["id"])
    end

    test "Salix Worker reply followed by 60 distinct milestones enters review with immutable first_result_seq",
         c do
      parent = self()

      RequestWorker.answer("Run milestone job", "Final Salix answer.", fn tid ->
        {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(c.group, tid)
        {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
        :ok = :sys.suspend(watch)
        send(parent, {:watch_suspended, watch})
      end)

      sent = ask!(c, %{}, "Run milestone job")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      # Wait for the Worker to publish its reply while the Task is still active (before Watch processes stop).
      settle_until(fn ->
        is_integer(
          get_in(task_record(c, task_id), ["metadata", "task_request", "pending_result_seq"])
        )
      end)

      assert_received {:watch_suspended, watch}
      on_exit(fn -> if Process.alive?(watch), do: :sys.resume(watch) end)

      record = task_record(c, task_id)
      assert record["status"] == "active"
      result_seq = get_in(record, ["metadata", "task_request", "pending_result_seq"])
      worker_agent_id = record["task_worker_agent_id"]

      last_seq =
        Enum.reduce(1..60, result_seq, fn i, _acc ->
          assert {:ok, %{"seq" => seq}} =
                   SalixIM.ConversationServer.append_group_conversation_agent_message(
                     c.group,
                     task_id,
                     worker_agent_id,
                     %{
                       "content" => [%{"type" => "milestone", "title" => "Step #{i}"}],
                       "client_request_id" => "salix-milestone-#{task_id}-#{i}"
                     }
                   )

          seq
        end)

      assert last_seq == result_seq + 60

      :ok = :sys.resume(watch)
      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               result_seq

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Final Salix answer."} =
               sent_view(c, sent["id"])
    end

    test "Salix Worker progress followed by worker_task_failure and 60 distinct milestones fails the Task",
         c do
      parent = self()

      RequestWorker.answer("Fail after progress", "Intermediate progress.", fn tid ->
        {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(c.group, tid)
        {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
        :ok = :sys.suspend(watch)
        send(parent, {:watch_suspended, watch})
      end)

      sent = ask!(c, %{}, "Fail after progress")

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
      assert record["status"] == "active"
      worker_agent_id = record["task_worker_agent_id"]

      assert {:ok, %{"seq" => failure_seq}} =
               SalixIM.ConversationServer.append_group_conversation_agent_message(
                 c.group,
                 task_id,
                 worker_agent_id,
                 %{
                   "content" => "Worker stopped due to runtime failure.",
                   "metadata" => %{"worker_task_failure" => true},
                   "client_request_id" => "salix-failure-#{task_id}"
                 }
               )

      last_seq =
        Enum.reduce(1..60, failure_seq, fn i, _acc ->
          assert {:ok, %{"seq" => seq}} =
                   SalixIM.ConversationServer.append_group_conversation_agent_message(
                     c.group,
                     task_id,
                     worker_agent_id,
                     %{
                       "content" => [%{"type" => "milestone", "title" => "Late step #{i}"}],
                       "client_request_id" => "salix-fail-milestone-#{task_id}-#{i}"
                     }
                   )

          seq
        end)

      assert last_seq == failure_seq + 60

      :ok = :sys.resume(watch)
      settle_after(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] in ["failed", "ready_for_review"] end)
      assert task_record(c, task_id)["status"] == "failed"

      run_receipts!(task_id)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
    end

    test "manual completion of a tracked Task after re-delegation without a frozen first_result_seq does not send stale progress",
         c do
      parent = self()

      RequestWorker.answer("Check the invoice", "Old estimate, still checking.", fn tid ->
        {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(c.group, tid)
        {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
        :ok = :sys.suspend(watch)
        send(parent, {:watch_suspended, watch})
      end)

      sent = ask!(c, %{}, "Check the invoice")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      # Worker posts progress at seq=2 while Task is still active (before Watch processes stop).
      settle_until(fn ->
        is_integer(
          get_in(task_record(c, task_id), ["metadata", "task_request", "pending_result_seq"])
        )
      end)

      assert_received {:watch_suspended, watch}
      on_exit(fn -> if Process.alive?(watch), do: :sys.resume(watch) end)

      assert task_record(c, task_id)["status"] == "active"

      # Owner re-delegates (clears pending_result_seq, sets pending_epoch_seq, first_result_seq stays nil).
      RequestWorker.answer("Wait, re-check the invoice.", nil)

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Wait, re-check the invoice.",
                   "client_request_id" => "redelegate-before-complete-" <> task_id
                 }
               )

      settle()

      record = task_record(c, task_id)
      assert get_in(record, ["metadata", "task_request", "pending_result_seq"]) == nil
      assert get_in(record, ["metadata", "task_request", "first_result_seq"]) == nil

      # Owner manually marks the Task completed before any reply to the new delegation.
      version = record["updated_at"]

      assert {:ok, %{"status" => "completed"}} =
               SalixIM.ConversationServer.set_task_status(
                 c.group,
                 task_id,
                 "completed",
                 version,
                 c.owner.user["id"]
               )

      :ok = :sys.resume(watch)

      assert get_in(task_record(c, task_id), ["metadata", "task_request", "first_result_seq"]) ==
               nil

      run_receipts!(task_id)
      assert %{"sender_status" => "accepted", "reply" => nil} = sent_view(c, sent["id"])
    end

    test "a frozen first_result_seq is still delivered if round 1 publish failed and a reopened round 2 then fails",
         c do
      prev_observer = SystemsRuntime.get_env(:salix_im, :task_status_observer)
      RequestWorker.answer("Quote the project", "Price is $100.")
      sent = ask!(c, %{}, "Quote the project")

      assert %{"task" => %{"id" => task_id}} =
               req(c.owner, :post, "#{c.incoming}/#{sent["id"]}/accept") |> expect_status(200)

      # Fail the observer during round 1's ready_for_review publication.
      SystemsRuntime.put_env(:salix_im, :task_status_observer, FailingObserver)

      on_exit(fn ->
        SystemsRuntime.put_env(:salix_im, :task_status_observer, prev_observer)
      end)

      SystemsClock.run_for(120_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)

      round1 = task_record(c, task_id)
      first_result_seq = get_in(round1, ["metadata", "task_request", "first_result_seq"])
      assert is_integer(first_result_seq) and first_result_seq > 0

      # Restore observer before round 2 reopens and fails without a reply.
      SystemsRuntime.put_env(:salix_im, :task_status_observer, prev_observer)
      RequestWorker.answer("Also check the annex", nil)

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 c.group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.owner.user["id"],
                   "content" => "Also check the annex",
                   "client_request_id" => "reopen-then-fail-" <> task_id
                 }
               )

      settle_until(fn -> task_record(c, task_id)["status"] == "active" end)
      settle_after(600_000)
      settle_until(fn -> task_record(c, task_id)["status"] == "failed" end)

      failed_record = task_record(c, task_id)

      assert get_in(failed_record, ["metadata", "task_request", "first_result_seq"]) ==
               first_result_seq

      # Even after status recovery and running all receipts (including the failed-status receipt),
      # the frozen round-1 reply is delivered.
      assert {:ok, _} =
               SalixIM.ConversationServer.recover_log(
                 c.group,
                 task_id,
                 {failed_record["message_tail_seq"], failed_record["provider_status_version"]}
               )

      run_receipts!(task_id)

      assert %{"sender_status" => "replied", "reply" => "Price is $100."} =
               sent_view(c, sent["id"])
    end
  end
end
