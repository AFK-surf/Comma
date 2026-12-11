defmodule SalixIM.TaskTitleRefinementTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{Conversations, ConversationServer, TaskTitleRefinement}
  alias SalixStore.{Ids, S3}

  defmodule FakeRefiner do
    @behaviour SalixIM.Ports.TaskTitleRefiner

    @responder_key {__MODULE__, :responder}
    @scheduler_key {__MODULE__, :scheduler}

    def set_responder(fun), do: SystemsRuntime.PersistentTerm.put(@responder_key, fun)
    def set_scheduler(fun), do: SystemsRuntime.PersistentTerm.put(@scheduler_key, fun)

    def clear do
      SystemsRuntime.PersistentTerm.erase(@responder_key)
      SystemsRuntime.PersistentTerm.erase(@scheduler_key)
    end

    @impl true
    def schedule(tenant_id, conversation_id, fun) do
      case SystemsRuntime.PersistentTerm.get(@scheduler_key, nil) do
        handler when is_function(handler, 3) -> handler.(tenant_id, conversation_id, fun)
        _ -> :ok
      end
    end

    @impl true
    def refine(request, identity) do
      case SystemsRuntime.PersistentTerm.get(@responder_key, nil) do
        fun when is_function(fun, 2) -> fun.(request, identity)
        _ -> {:ok, :keep}
      end
    end
  end

  defp sample_conv(overrides \\ %{}) do
    Map.merge(
      %{
        "kind" => "agent_task",
        "status" => "active",
        "title" => "Initial task draft",
        "conversation_id" => "conv1_test",
        TaskTitleRefinement.field() => TaskTitleRefinement.initial_state()
      },
      overrides
    )
  end

  defp msg(seq, actor_type, text) do
    %{
      "seq" => seq,
      "actor_type" => actor_type,
      "content" => [%{"type" => "text", "text" => text}]
    }
  end

  describe "threshold_decision/3" do
    test "skips legacy Tasks without dynamic_title state" do
      legacy = sample_conv() |> Map.delete(TaskTitleRefinement.field())

      msgs = [
        msg(1, "agent", "Seed prompt"),
        msg(2, "agent", String.duplicate("a", 80)),
        msg(3, "user", String.duplicate("b", 80)),
        msg(4, "agent", String.duplicate("c", 80))
      ]

      assert :skip = TaskTitleRefinement.threshold_decision(legacy, msgs)
    end

    test "skips below message count or character threshold" do
      conv = sample_conv()

      msgs = [
        msg(1, "agent", "Initial task prompt with enough text"),
        msg(2, "agent", String.duplicate("a", 80)),
        msg(3, "user", String.duplicate("b", 80))
      ]

      assert :skip = TaskTitleRefinement.threshold_decision(conv, msgs)

      short_msgs = [
        msg(1, "agent", "Seed"),
        msg(2, "agent", "ok"),
        msg(3, "user", "thanks"),
        msg(4, "agent", "done")
      ]

      assert :skip = TaskTitleRefinement.threshold_decision(conv, short_msgs)
    end

    test "ignores system messages when counting threshold" do
      conv = sample_conv()

      msgs = [
        msg(1, "agent", "Seed"),
        msg(2, "system", String.duplicate("x", 200)),
        msg(3, "user", String.duplicate("y", 100)),
        msg(4, "agent", String.duplicate("z", 100))
      ]

      assert :skip = TaskTitleRefinement.threshold_decision(conv, msgs)
    end

    test "triggers first refinement once >= 3 new visible messages and >= 120 chars accumulate" do
      conv = sample_conv(%{"status" => "in_progress"})

      msgs = [
        msg(1, "agent", "Seed prompt"),
        msg(
          2,
          "agent",
          "Investigated the login timeout across staging sessions and traced the issue."
        ),
        msg(3, "user", "Please also check OAuth token refresh retries on mobile clients."),
        msg(4, "agent", "Found stale clock skew in refresh token validation and patched it.")
      ]

      assert {:refine, decision} = TaskTitleRefinement.threshold_decision(conv, msgs)
      assert decision.new_message_count == 3
      assert decision.new_char_count >= 120
      assert decision.last_seq == 4
      assert decision.refinements == 0
      assert decision.transcript =~ "OAuth token refresh"
    end

    test "triggers placeholder fast-path only on first attempt and not on normal Task for titles" do
      placeholder_conv = sample_conv(%{"title" => "Task for Worker"})

      msgs = [
        msg(1, "user", "Download the launch video and summarize key takeaways in Chinese")
      ]

      assert {:refine, decision} = TaskTitleRefinement.threshold_decision(placeholder_conv, msgs)
      assert decision.new_message_count == 1
      assert decision.last_seq == 1

      after_attempt =
        sample_conv(%{
          "title" => "Task for Worker",
          TaskTitleRefinement.field() => %{
            "last_seq" => 1,
            "refinements" => 0,
            "attempts" => 1,
            "locked" => false
          }
        })

      assert :skip = TaskTitleRefinement.threshold_decision(after_attempt, msgs)

      normal_conv = sample_conv(%{"title" => "Task for onboarding docs"})
      assert :skip = TaskTitleRefinement.threshold_decision(normal_conv, msgs)
    end

    test "requires >= 6 messages and >= 300 chars for subsequent refinements and stops at caps" do
      conv =
        sample_conv(%{
          TaskTitleRefinement.field() => %{
            "last_seq" => 4,
            "refinements" => 1,
            "attempts" => 1,
            "locked" => false
          }
        })

      five_msgs = for seq <- 5..9, do: msg(seq, "agent", String.duplicate("a", 80))
      assert :skip = TaskTitleRefinement.threshold_decision(conv, five_msgs)

      six_msgs = for seq <- 5..10, do: msg(seq, "agent", String.duplicate("a", 60))
      assert {:refine, decision} = TaskTitleRefinement.threshold_decision(conv, six_msgs)
      assert decision.new_message_count == 6
      assert decision.last_seq == 10

      capped_refinements =
        sample_conv(%{
          TaskTitleRefinement.field() => %{
            "last_seq" => 4,
            "refinements" => 3,
            "attempts" => 3,
            "locked" => false
          }
        })

      assert :skip = TaskTitleRefinement.threshold_decision(capped_refinements, six_msgs)

      capped_attempts =
        sample_conv(%{
          TaskTitleRefinement.field() => %{
            "last_seq" => 4,
            "refinements" => 0,
            "attempts" => 6,
            "locked" => false
          }
        })

      assert :skip = TaskTitleRefinement.threshold_decision(capped_attempts, six_msgs)
    end

    test "skips locked, non-task, or closed conversations" do
      msgs = for seq <- 1..5, do: msg(seq, "agent", String.duplicate("x", 60))

      locked =
        sample_conv(%{
          TaskTitleRefinement.field() => %{
            "last_seq" => 1,
            "refinements" => 0,
            "attempts" => 0,
            "locked" => true
          }
        })

      assert :skip = TaskTitleRefinement.threshold_decision(locked, msgs)

      assert :skip =
               TaskTitleRefinement.threshold_decision(sample_conv(%{"kind" => "user_chat"}), msgs)

      assert :skip =
               TaskTitleRefinement.threshold_decision(
                 sample_conv(%{"status" => "completed"}),
                 msgs
               )
    end
  end

  describe "ConversationServer integration" do
    setup do
      SalixIM.TestSupport.Fleet.stop_all!()
      previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
      previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
      SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
      SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
      SalixAgent.LLM.Mock.script([])
      start_supervised!(S3.Fake)

      on_exit(fn ->
        FakeRefiner.clear()
        SalixIM.TestSupport.Fleet.stop_all!()
        SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3)

        if is_nil(previous_llm),
          do: SystemsRuntime.delete_env(:salix_agent, :llm),
          else: SystemsRuntime.put_env(:salix_agent, :llm, previous_llm)
      end)

      suffix = SystemsRuntime.Proc.unique_integer([:positive])
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = Ids.new_group_id(tenant_id)
      SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "title-ref-#{suffix}"})

      agent =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "name" => "worker-#{suffix}"
        })

      agent_id =
        case agent do
          %{"agent_id" => id} -> id
          id when is_binary(id) -> id
        end

      user_id = "usr_#{suffix}"

      {:ok, group_id: group_id, agent_id: agent_id, user_id: user_id}
    end

    defp create_task(group_id, agent_id, user_id, title) do
      {:ok, created} =
        ConversationServer.create_group_conversation(group_id, %{
          "kind" => "agent_task",
          "title" => title,
          "status" => "active",
          "participants" => [
            %{
              "actor_type" => "agent",
              "agent_id" => agent_id,
              "role" => "worker",
              "payload" => %{"session_id" => Ids.new_session_id()}
            },
            %{"actor_type" => "user", "user_id" => user_id, "role" => "member"}
          ]
        })

      {created["conversation_id"], created}
    end

    defp send_msg(group_id, conv_id, "agent", agent_id, text) do
      ConversationServer.append_group_conversation_agent_message(group_id, conv_id, agent_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => agent_id,
        "content" => text
      })
    end

    defp send_msg(group_id, conv_id, "user", user_id, text) do
      ConversationServer.append_group_conversation_message(group_id, conv_id, %{
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => user_id,
        "content" => text
      })
    end

    test "commit hook fires end-to-end, refines title, and hides internal dynamic_title from API",
         %{group_id: group_id, agent_id: agent_id, user_id: user_id} do
      prev_enabled = SystemsRuntime.get_env(:salix_im, :dynamic_task_titles)
      prev_refiner = SystemsRuntime.get_env(:salix_im, :task_title_refiner)
      test_pid = self()

      on_exit(fn ->
        SystemsRuntime.put_env(:salix_im, :dynamic_task_titles, prev_enabled)
        SystemsRuntime.put_env(:salix_im, :task_title_refiner, prev_refiner)
      end)

      SystemsRuntime.put_env(:salix_im, :dynamic_task_titles, true)
      SystemsRuntime.put_env(:salix_im, :task_title_refiner, FakeRefiner)

      FakeRefiner.set_scheduler(fn tenant_id, conv_id, fun ->
        send(test_pid, {:scheduled_refine, tenant_id, conv_id, fun})
        :ok
      end)

      FakeRefiner.set_responder(fn request, identity ->
        assert identity.agent_id == agent_id
        assert request.current_title == "Draft task"
        {:ok, {:update, "修复移动端登录超时"}}
      end)

      {conv_id, created} = create_task(group_id, agent_id, user_id, "Draft task")
      refute Map.has_key?(created, TaskTitleRefinement.field())

      {:ok, _} = send_msg(group_id, conv_id, "user", user_id, "Initial task seed prompt.")
      refute_received {:scheduled_refine, _, ^conv_id, _}

      {:ok, _} =
        send_msg(
          group_id,
          conv_id,
          "agent",
          agent_id,
          "Investigated mobile login timeout across staging sessions and traced clock skew."
        )

      refute_received {:scheduled_refine, _, ^conv_id, _}

      {:ok, _} =
        send_msg(
          group_id,
          conv_id,
          "user",
          user_id,
          "Please verify refresh token retries and check iOS background resume as well."
        )

      refute_received {:scheduled_refine, _, ^conv_id, _}

      {:ok, _} =
        send_msg(
          group_id,
          conv_id,
          "agent",
          agent_id,
          "Fixed refresh token validation leeway and verified staging mobile sign-in passes."
        )

      assert_received {:scheduled_refine, _t4, ^conv_id, run_refinement}
      assert :ok = run_refinement.()

      {:ok, updated} = Conversations.get_group_conversation(group_id, conv_id)
      assert updated["title"] == "修复移动端登录超时"
      refute Map.has_key?(updated, TaskTitleRefinement.field())

      {:ok, ctx} = ConversationServer.get_dynamic_title_context(group_id, conv_id)
      assert ctx.dynamic_title["refinements"] == 1
      assert ctx.dynamic_title["attempts"] == 1
      assert ctx.dynamic_title["last_seq"] == 4
      assert ctx.dynamic_title["locked"] == false
    end

    test "concurrent human rename stays locked even when in-flight refiner returns :keep", %{
      group_id: group_id,
      agent_id: agent_id,
      user_id: user_id
    } do
      {conv_id, _created} = create_task(group_id, agent_id, user_id, "Initial draft")

      {:ok, _} = send_msg(group_id, conv_id, "user", user_id, "Seed prompt.")
      {:ok, _} = send_msg(group_id, conv_id, "agent", agent_id, String.duplicate("detail ", 12))
      {:ok, _} = send_msg(group_id, conv_id, "user", user_id, String.duplicate("more ", 12))
      {:ok, _} = send_msg(group_id, conv_id, "agent", agent_id, String.duplicate("result ", 12))

      FakeRefiner.set_responder(fn _request, _identity ->
        {:ok, _} =
          ConversationServer.update_group_conversation(group_id, conv_id, %{
            "title" => "Human custom title"
          })

        {:ok, :keep}
      end)

      assert {:ok, :kept} =
               TaskTitleRefinement.refine_now(group_id, conv_id, refiner: FakeRefiner)

      {:ok, ctx} = ConversationServer.get_dynamic_title_context(group_id, conv_id)
      assert ctx.title == "Human custom title"
      assert ctx.dynamic_title["locked"] == true

      for i <- 5..10 do
        {:ok, _} =
          send_msg(group_id, conv_id, "agent", agent_id, String.duplicate("extra#{i} ", 12))
      end

      FakeRefiner.set_responder(fn _req, _id -> {:ok, {:update, "Should never apply"}} end)

      assert {:ok, :skipped} =
               TaskTitleRefinement.refine_now(group_id, conv_id, refiner: FakeRefiner)

      {:ok, after_check} = Conversations.get_group_conversation(group_id, conv_id)
      assert after_check["title"] == "Human custom title"
    end

    test "replacing metadata via update_group_conversation preserves dynamic_title lock and counters",
         %{group_id: group_id, agent_id: agent_id, user_id: user_id} do
      {conv_id, _created} = create_task(group_id, agent_id, user_id, "Initial draft")

      {:ok, _} =
        ConversationServer.update_group_conversation(group_id, conv_id, %{
          "title" => "Renamed via CFT"
        })

      {:ok, _} =
        ConversationServer.update_group_conversation(group_id, conv_id, %{
          "metadata" => %{"custom_flag" => true}
        })

      {:ok, ctx} = ConversationServer.get_dynamic_title_context(group_id, conv_id)
      assert ctx.dynamic_title["locked"] == true
    end

    test "refiner error advances last_seq and increments attempts to prevent retry storms", %{
      group_id: group_id,
      agent_id: agent_id,
      user_id: user_id
    } do
      {conv_id, _created} = create_task(group_id, agent_id, user_id, "Initial draft")

      {:ok, _} = send_msg(group_id, conv_id, "user", user_id, "Seed prompt.")
      {:ok, _} = send_msg(group_id, conv_id, "agent", agent_id, String.duplicate("alpha ", 12))
      {:ok, _} = send_msg(group_id, conv_id, "user", user_id, String.duplicate("beta ", 12))
      {:ok, _} = send_msg(group_id, conv_id, "agent", agent_id, String.duplicate("gamma ", 12))

      FakeRefiner.set_responder(fn _req, _id -> {:error, :model_unavailable} end)

      assert {:error, :model_unavailable} =
               TaskTitleRefinement.refine_now(group_id, conv_id, refiner: FakeRefiner)

      {:ok, ctx} = ConversationServer.get_dynamic_title_context(group_id, conv_id)
      assert ctx.dynamic_title["last_seq"] == 4
      assert ctx.dynamic_title["attempts"] == 1
      assert ctx.dynamic_title["refinements"] == 0

      assert {:ok, :skipped} =
               TaskTitleRefinement.refine_now(group_id, conv_id, refiner: FakeRefiner)
    end
  end
end
