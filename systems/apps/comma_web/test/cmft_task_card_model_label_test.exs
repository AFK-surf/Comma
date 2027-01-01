defmodule CommaWeb.CmftTaskCardModelLabelTest do
  use SystemsClock.Case, async: false

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias Comma.Ports.CmftControl
  alias Comma.Ports.CmftControl.Cache
  alias CommaWeb.{ChannelBridge, CmftRuntimeEvents}

  alias SalixIM.{
    AgentModelLabel,
    ConversationServer,
    Conversations,
    Provider.LarkSuite.Region,
    Provider.LarkSuite.TaskCard,
    Provider.Slack,
    ProviderConnects,
    ProviderConversationInput,
    SlackTaskCard,
    TaskCardProjection
  }

  @envs [
    {:salix_im, :cmft_model_label_mod},
    {:salix_im, :slack_req_options},
    {:salix_im, :feishu_api_base_url},
    {:salix_im, :lark_api_base_url},
    {:comma_core, :cmft_control_rpc_timeout_ms}
  ]

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    ok_slack_plug = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      params = decode_slack_body(raw)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          "ok" => true,
          "channel" => params["channel"] || "C1",
          "ts" => params["ts"] || "1700000001.000200"
        })
      )
    end

    SystemsRuntime.put_env(:salix_im, :cmft_model_label_mod, ChannelBridge)
    SystemsRuntime.put_env(:salix_im, :slack_req_options, plug: ok_slack_plug, retry: false)
    Cache.reset_all()

    org = insert_org!("cmft-card-model")
    project = insert_project!(org, "swarm-card-model")
    router = insert_router_agent!(org, project)
    worker_id = insert_worker!(org, project, "Builder")

    on_exit(fn ->
      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)

      Cache.reset_all()
      BridgeForTeams.Repo.delete(org)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {:ok, org: org, project: project, router: router, worker_id: worker_id}
  end

  describe "ChannelBridge.resolve_worker_model_label/2 + AgentModelLabel.resolve/3" do
    test "resolves empty label for bound workspace without override, explicit cmft_config, managed station default, cft_unavailable fail-closed, and passthrough for cloud",
         %{project: project, worker_id: worker_id} do
      session_model = %{"kind" => "catalog", "model" => "claude-opus-5-5"}
      conv = %{"agent_group_id" => project.salix_group_id, "runs_on" => nil}

      # 1. Cloud project -> passthrough -> Salix session_model
      assert AgentModelLabel.resolve(worker_id, session_model, conversation: conv) ==
               "claude-opus-5-5"

      # 2. Managed CMFT station (no workspace device) without cmft_config -> claude · runtime default
      {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)
      project = BridgeForTeams.Repo.get!(Project, project.id)
      Cache.reset_all()

      assert AgentModelLabel.resolve(worker_id, session_model, conversation: conv) ==
               "claude · runtime default"

      # 3. Known CMFT group temporarily unavailable (:cft_unavailable) -> "" (never leaks claude-opus-5-5)
      assert Cache.last_known_member?(project.salix_group_id)
      SystemsRuntime.put_env(:comma_core, :cmft_control_rpc_timeout_ms, 0)
      Cache.invalidate()

      assert {:error, :cft_unavailable} =
               CmftControl.resolve_cmft_project(project.salix_group_id)

      assert AgentModelLabel.resolve(worker_id, session_model, conversation: conv) == ""

      SystemsRuntime.delete_env(:comma_core, :cmft_control_rpc_timeout_ms)
      Cache.reset_all()

      # 4. Bound Monoid workspace without cmft_config override -> "" (never leaks session_model)
      project =
        project
        |> Ecto.Changeset.change(
          cmft_workspace_device_id: "dvc_ws_1",
          cmft_workspace_mode: "full"
        )
        |> BridgeForTeams.Repo.update!()

      Cache.reset_all()

      assert AgentModelLabel.resolve(worker_id, session_model, conversation: conv) == ""

      # 5. Bound Monoid workspace with explicit cmft_config -> runtime · model
      _project =
        project
        |> Ecto.Changeset.change(cmft_config: %{"runtime" => "codex", "model" => "gpt-6"})
        |> BridgeForTeams.Repo.update!()

      Cache.reset_all()

      assert AgentModelLabel.resolve(worker_id, session_model, conversation: conv) ==
               "codex · gpt-6"

      # 6. Explicit runs_on Task does not use CMFT label
      assert AgentModelLabel.resolve(worker_id, session_model,
               conversation: Map.put(conv, "runs_on", %{"kind" => "sandbox"})
             ) == "claude-opus-5-5"
    end
  end

  describe "CmftRuntimeEvents.usage/2 end-to-end Task card model refresh" do
    test "does not bump conversation updated_at or conflict with accept_task_review(review_version)",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_review_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "Review Version Immutability", "content" => "Finish work"}
        )

      conversation_id = task["conversation_id"]
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)
      thread_key = ChannelBridge.thread_key(project.id, "worker", worker_id, primary_session_id)
      record_thread!(thread_key, project.id, group_id, conversation_id, device_id)

      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)

      _card =
        add_slack_card!(
          group_id,
          conversation_id,
          initial,
          "con_rev",
          "C_REV",
          "1700000000.000100",
          %{
            "task_id" => "comma_rev_1",
            "message_ts" => "1700000001.000100"
          }
        )

      {:ok, %{"updated_at" => review_version}} =
        ConversationServer.update_group_conversation(group_id, conversation_id, %{
          "status" => "ready_for_review"
        })

      source = workspace_source(org, group_id, device_id)

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_rev_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "gemini-4-neon",
                 "at_ms" => 5_000,
                 "input_tokens" => 100,
                 "output_tokens" => 50
               })

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_rev_2",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "codex",
                 "model" => "gpt-6",
                 "at_ms" => 6_000,
                 "input_tokens" => 80,
                 "output_tokens" => 40
               })

      {:ok, after_usage} = Conversations.get_group_conversation(group_id, conversation_id)
      assert after_usage["updated_at"] == review_version

      assert {:ok, %{"status" => "completed"}} =
               ConversationServer.accept_task_review(group_id, conversation_id, review_version)
    end

    test "A->B->A concurrent interleaving, ordered B then A, and same-ms duplicate A converge cleanly on Slack, Feishu, and Lark",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_aba_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "A-B-A Concurrency", "content" => "Investigate"}
        )

      conversation_id = task["conversation_id"]
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)
      thread_key = ChannelBridge.thread_key(project.id, "worker", worker_id, primary_session_id)
      record_thread!(thread_key, project.id, group_id, conversation_id, device_id)
      source = workspace_source(org, group_id, device_id)

      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)

      slack_card =
        add_slack_card!(
          group_id,
          conversation_id,
          initial,
          "con_aba",
          "C_ABA",
          "1700000000.000100",
          %{
            "task_id" => "comma_aba_1",
            "message_ts" => "1700000001.000100",
            "lifecycle" => "completed",
            "output" => "Shipped PR #1",
            "model_label" => "agy · model-a",
            "render_repair_required" => false
          }
        )

      # 1. Seed A@1, then report B@2 and A@3 before delivering either trigger
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_aba_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "model-a",
                 "at_ms" => 1_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_aba_2",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "codex",
                 "model" => "model-b",
                 "at_ms" => 2_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_aba_3",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "model-a",
                 "at_ms" => 3_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      [msg_1, msg_2, msg_3] =
        refresh_events(group_id, conversation_id, slack_card["participant_id"])

      assert msg_1["idempotency_key"] =~ ":turn_aba_1"
      assert msg_2["idempotency_key"] =~ ":turn_aba_2"
      assert msg_3["idempotency_key"] =~ ":turn_aba_3"

      persisted_a = slack_card["payload"]

      # Concurrent interleaving: A@3 delivers first (:noop), then stale B@2 trigger delivers
      # Because refresh/2 reads latest cmft_turn_usages row (A@3), B@2 NEVER regresses the card!
      rec_a3 = delivery_rec(group_id, conversation_id, persisted_a, msg_3)
      assert {:ok, :noop, desired_after_a3, nil} = SlackTaskCard.project(rec_a3)
      assert desired_after_a3["model_label"] == "agy · model-a"

      rec_b2_late = delivery_rec(group_id, conversation_id, desired_after_a3, msg_2)
      assert {:ok, :noop, desired_after_b2_late, nil} = SlackTaskCard.project(rec_b2_late)
      assert desired_after_b2_late["model_label"] == "agy · model-a"

      for region <- [Region.feishu(), Region.lark()] do
        lark_a =
          Map.merge(initial, %{
            "projection" => region.task_card_kind,
            "task_id" => "comma_aba_" <> "#{region.provider}",
            "chat_id" => "oc_123",
            "reply_message_id" => "om_src",
            "card_message_id" => "om_card",
            "lifecycle" => "completed",
            "output" => "Shipped PR #1",
            "model_label" => "agy · model-a",
            "render_repair_required" => false
          })

        assert {:ok, :noop, l_a3, nil} =
                 TaskCard.project(delivery_rec(group_id, conversation_id, lark_a, msg_3), region)

        assert {:ok, :noop, l_b2, nil} =
                 TaskCard.project(delivery_rec(group_id, conversation_id, l_a3, msg_2), region)

        assert l_b2["model_label"] == "agy · model-a"
      end

      # 2. Ordered B then A: report B@4, deliver & persist B, then report A@5 and deliver -> switches back to A
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_aba_4",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "codex",
                 "model" => "model-b",
                 "at_ms" => 4_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      msg_4 = List.last(refresh_events(group_id, conversation_id, slack_card["participant_id"]))

      assert {:ok, :update, desired_b4, rendered_b4} =
               SlackTaskCard.project(delivery_rec(group_id, conversation_id, persisted_a, msg_4))

      assert desired_b4["model_label"] == "codex · model-b"
      assert desired_b4["lifecycle"] == "completed"
      assert desired_b4["output"] == "Shipped PR #1"
      assert desired_b4["recent_messages"] == initial["recent_messages"]
      assert Jason.encode!(rendered_b4) =~ "Model: codex · model-b"

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_aba_5",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "model-a",
                 "at_ms" => 5_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      msg_5 = List.last(refresh_events(group_id, conversation_id, slack_card["participant_id"]))

      assert {:ok, :update, desired_a5, rendered_a5} =
               SlackTaskCard.project(delivery_rec(group_id, conversation_id, desired_b4, msg_5))

      assert desired_a5["model_label"] == "agy · model-a"
      assert desired_a5["lifecycle"] == "completed"
      assert desired_a5["output"] == "Shipped PR #1"
      assert desired_a5["recent_messages"] == initial["recent_messages"]
      assert Jason.encode!(rendered_a5) =~ "Model: agy · model-a"

      for region <- [Region.feishu(), Region.lark()] do
        lark_b4 =
          Map.merge(initial, %{
            "projection" => region.task_card_kind,
            "task_id" => "comma_aba_ord_" <> "#{region.provider}",
            "chat_id" => "oc_123",
            "reply_message_id" => "om_src",
            "card_message_id" => "om_card",
            "lifecycle" => "completed",
            "output" => "Shipped PR #1",
            "model_label" => "codex · model-b",
            "render_repair_required" => false
          })

        assert {:ok, :update, l_a5, l_rendered} =
                 TaskCard.project(delivery_rec(group_id, conversation_id, lark_b4, msg_5), region)

        assert l_a5["model_label"] == "agy · model-a"
        assert Jason.encode!(l_rendered) =~ "Model: agy · model-a"
      end

      # 3. Same-millisecond A, B, then duplicate A: on_conflict: :nothing keeps A's earlier created_at, so B wins
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_same_ms_a",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "same-ms-a",
                 "at_ms" => 10_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_same_ms_b",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "codex",
                 "model" => "same-ms-b",
                 "at_ms" => 10_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_same_ms_a",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "same-ms-a",
                 "at_ms" => 10_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert {:ok, {"codex", "same-ms-b"}} =
               Cmft.latest_worker_session_model(project.id, worker_id, primary_session_id)
    end

    test "late card snapshot gap and missed first trigger converge on initial :post, ordinary delivery, and :duplicate retry",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_late_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "Late Card Snapshot Gap", "content" => "Do work"}
        )

      conversation_id = task["conversation_id"]
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)
      thread_key = ChannelBridge.thread_key(project.id, "worker", worker_id, primary_session_id)
      record_thread!(thread_key, project.id, group_id, conversation_id, device_id)
      source = workspace_source(org, group_id, device_id)

      # 1. Build initial_payload from pre-usage snapshot (no model_label)
      {:ok, conv_before} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, stale_initial} = TaskCardProjection.initial_payload(conv_before)
      refute Map.has_key?(stale_initial, "model_label")

      # 2. Worker reports usage BEFORE any card is registered (participant enumeration sees 0 cards)
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_late_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "gemini-4-neon",
                 "at_ms" => 5_000,
                 "input_tokens" => 100,
                 "output_tokens" => 50
               })

      # 3. Subsequent initial_payload/1 reads cmft_turn_usages directly
      {:ok, fresh_initial} = TaskCardProjection.initial_payload(conv_before)
      assert fresh_initial["model_label"] == "agy · gemini-4-neon"

      # 4. Card created from stale_initial still converges on its very first :post via refresh/2
      slack_unposted =
        Map.merge(stale_initial, %{
          "projection" => "slack_task_card",
          "task_id" => "comma_gap_slack",
          "connect_id" => "con_gap",
          "channel_id" => "C_GAP",
          "thread_ts" => "1700000000.000100",
          "message_ts" => ""
        })

      first_post_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "conversation_title" => stale_initial["title"],
        "conversation_status" => "active",
        "message_seq" => 1,
        "source_actor_type" => "system",
        "message_content" => "Task created",
        "message_metadata" => %{},
        "participant_payload" => slack_unposted
      }

      assert {:ok, :post, posted_slack, rendered_slack} = SlackTaskCard.project(first_post_rec)
      assert posted_slack["model_label"] == "agy · gemini-4-neon"
      assert Jason.encode!(rendered_slack) =~ "Model: agy · gemini-4-neon"

      for region <- [Region.feishu(), Region.lark()] do
        lark_unposted =
          Map.merge(stale_initial, %{
            "projection" => region.task_card_kind,
            "task_id" => "comma_gap_" <> "#{region.provider}",
            "chat_id" => "oc_gap",
            "reply_message_id" => "om_gap_src",
            "card_message_id" => ""
          })

        assert {:ok, :post, posted_lark, rendered_lark} =
                 TaskCard.project(
                   Map.put(first_post_rec, "participant_payload", lark_unposted),
                   region
                 )

        assert posted_lark["model_label"] == "agy · gemini-4-neon"
        assert Jason.encode!(rendered_lark) =~ "Model: agy · gemini-4-neon"
      end

      # 5. Existing posted card that missed turn_late_1's trigger converges on:
      #    (a) any subsequent ordinary delivery, AND
      #    (b) :duplicate retry of turn_late_1
      missed_card =
        add_slack_card!(
          group_id,
          conversation_id,
          stale_initial,
          "con_missed",
          "C_MISSED",
          "1700000000.000200",
          %{"task_id" => "comma_missed_1", "message_ts" => "1700000001.000200"}
        )

      ordinary_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "conversation_title" => stale_initial["title"],
        "conversation_status" => "active",
        "message_seq" => 2,
        "source_actor_type" => "agent",
        "source_agent_id" => worker_id,
        "message_content" => "Working on it",
        "message_metadata" => %{},
        "participant_payload" => missed_card["payload"]
      }

      assert {:ok, :update, converged_ordinary, rendered_ordinary} =
               SlackTaskCard.project(ordinary_rec)

      assert converged_ordinary["model_label"] == "agy · gemini-4-neon"
      assert Jason.encode!(rendered_ordinary) =~ "Model: agy · gemini-4-neon"

      assert refresh_events(group_id, conversation_id, missed_card["participant_id"]) == []

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_late_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "gemini-4-neon",
                 "at_ms" => 5_000,
                 "input_tokens" => 100,
                 "output_tokens" => 50
               })

      assert [retry_msg] =
               refresh_events(group_id, conversation_id, missed_card["participant_id"])

      assert retry_msg["idempotency_key"] =~
               "task-card-model:#{missed_card["participant_id"]}:turn_late_1"

      assert {:ok, :update, converged_retry, _} =
               SlackTaskCard.project(
                 delivery_rec(group_id, conversation_id, missed_card["payload"], retry_msg)
               )

      assert converged_retry["model_label"] == "agy · gemini-4-neon"
    end

    test "updates multiple active cards independently, enforces primary-only multi-session ownership, and skips rollup anchor/member, quarantined, router, and swarm request usage",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_model_2"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "Multi Card & Session Task", "content" => "Do work"}
        )

      conversation_id = task["conversation_id"]
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)

      # Add a real secondary worker session on the same Task
      secondary_session_id = "ses1_0000000000000088999"

      {:ok, _secondary_participant} =
        ConversationServer.ensure_group_conversation_agent_participant(
          group_id,
          conversation_id,
          %{
            "agent_id" => worker_id,
            "role_label" => "worker",
            "target_key" => "reviewer",
            "payload" => %{
              "session_id" => secondary_session_id,
              "session_slot" => "reviewer"
            }
          }
        )

      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)
      refute Map.has_key?(initial, "model_label")

      # Two independent active cards (backed by a real stubbed Slack connect so delivery succeeds)
      # + rollup anchor + rollup member + quarantined card
      slack_connect =
        org.salix_tenant_id
        |> create_slack_connect_record!(group_id, worker_id)
        |> Map.put("bot_token", "xoxb-dual")

      slack_connect_id = slack_connect["connect_id"]

      active_card_1 =
        add_slack_card!(
          group_id,
          conversation_id,
          initial,
          slack_connect_id,
          "C1",
          "1700000000.000100",
          %{
            "task_id" => "comma_active_1",
            "message_ts" => "1700000001.000200",
            "render_repair_required" => false
          }
        )

      active_card_2 =
        add_slack_card!(
          group_id,
          conversation_id,
          initial,
          slack_connect_id,
          "C2",
          "1700000000.000150",
          %{
            "task_id" => "comma_active_2",
            "message_ts" => "1700000001.000250",
            "render_repair_required" => false
          }
        )

      rollup_anchor_card =
        add_slack_card!(group_id, conversation_id, initial, "con_3", "C3", "1700000000.000180", %{
          "task_id" => "comma_anchor_1",
          "message_ts" => "1700000001.000280",
          "rollup_rows" => [
            %{
              "conversation_id" => "cnv1_00000000000000009998",
              "title" => "Sibling task",
              "lifecycle" => "active",
              "summary" => ""
            }
          ]
        })

      member_card =
        add_slack_card!(group_id, conversation_id, initial, "con_4", "C4", "1700000000.000200", %{
          "task_id" => "comma_member_1",
          "message_ts" => "",
          "rollup_anchor" => %{
            "conversation_id" => "cnv1_00000000000000009999",
            "participant_id" => "prt_anchor"
          }
        })

      quarantined_card =
        add_slack_card!(group_id, conversation_id, initial, "con_5", "C5", "1700000000.000300", %{
          "task_id" => "comma_quarantined_1",
          "message_ts" => "1700000001.000300",
          "blocked_reason" => ":task_card_identity_conflict"
        })

      primary_thread =
        ChannelBridge.thread_key(project.id, "worker", worker_id, primary_session_id)

      secondary_thread =
        ChannelBridge.thread_key(project.id, "worker", worker_id, secondary_session_id)

      record_thread!(primary_thread, project.id, group_id, conversation_id, device_id)
      record_thread!(secondary_thread, project.id, group_id, conversation_id, device_id)

      source = workspace_source(org, group_id, device_id)

      # 1. Secondary worker session usage does NOT touch primary cards
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_secondary_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => secondary_session_id,
                 "thread_key" => secondary_thread,
                 "runtime" => "codex",
                 "model" => "gpt-6",
                 "at_ms" => 1_000,
                 "input_tokens" => 50,
                 "output_tokens" => 25
               })

      assert refresh_events(group_id, conversation_id, active_card_1["participant_id"]) == []
      assert refresh_events(group_id, conversation_id, active_card_2["participant_id"]) == []

      # 2. Primary worker session usage triggers refresh for BOTH active cards independently
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_primary_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => primary_thread,
                 "conversation_id" => "cnv1_bogus_untrusted",
                 "runtime" => "agy",
                 "model" => "gemini-4-neon",
                 "at_ms" => 2_000,
                 "input_tokens" => 100,
                 "output_tokens" => 50
               })

      assert [ev1] = refresh_events(group_id, conversation_id, active_card_1["participant_id"])
      assert [ev2] = refresh_events(group_id, conversation_id, active_card_2["participant_id"])
      assert get_in(ev1, ["metadata", "task_card_model_refresh"]) == true
      assert get_in(ev2, ["metadata", "task_card_model_refresh"]) == true

      assert ev1["idempotency_key"] =~
               "task-card-model:#{active_card_1["participant_id"]}:turn_primary_1"

      assert ev2["idempotency_key"] =~
               "task-card-model:#{active_card_2["participant_id"]}:turn_primary_1"

      refute ev1["idempotency_key"] == ev2["idempotency_key"]

      # Both C1 and C2 complete real Slack.task_card :deliver with matching channel/ts receipts
      for {card, ev, expected_channel, expected_ts} <- [
            {active_card_1, ev1, "C1", "1700000001.000200"},
            {active_card_2, ev2, "C2", "1700000001.000250"}
          ] do
        rec =
          delivery_rec(group_id, conversation_id, card["payload"], ev)
          |> Map.merge(%{
            "participant_id" => card["participant_id"],
            "delivery_id" => "dlv_#{expected_channel}",
            "operation_ref" => "op_#{expected_channel}"
          })

        assert {:ok, %{"participant_receipt" => %{"payload" => persisted}}} =
                 Slack.task_card(org.salix_tenant_id, slack_connect, rec, :deliver)

        assert persisted["channel_id"] == expected_channel
        assert persisted["message_ts"] == expected_ts
        assert persisted["model_label"] == "agy · gemini-4-neon"
      end

      # Rollup anchor, rollup member, and quarantined cards received nothing
      assert refresh_events(group_id, conversation_id, rollup_anchor_card["participant_id"]) == []
      assert refresh_events(group_id, conversation_id, member_card["participant_id"]) == []
      assert refresh_events(group_id, conversation_id, quarantined_card["participant_id"]) == []

      # 3. Duplicate primary usage id does not duplicate either card's event (per-card idempotency_key)
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_primary_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => primary_thread,
                 "runtime" => "agy",
                 "model" => "gemini-4-neon",
                 "at_ms" => 2_000,
                 "input_tokens" => 100,
                 "output_tokens" => 50
               })

      assert length(refresh_events(group_id, conversation_id, active_card_1["participant_id"])) ==
               1

      assert length(refresh_events(group_id, conversation_id, active_card_2["participant_id"])) ==
               1

      # 4. Router usage and SwarmRequest usage do not touch Task cards or latest_worker_session_model
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_router_1",
                 "project_id" => project.id,
                 "agent_id" => router_id,
                 "thread_key" => "cmft:router:" <> project.id,
                 "runtime" => "codex",
                 "model" => "gpt-6",
                 "at_ms" => 3_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_req_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => "cft_req:srq_123",
                 "runtime" => "codex",
                 "model" => "gpt-6",
                 "at_ms" => 4_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert length(refresh_events(group_id, conversation_id, active_card_1["participant_id"])) ==
               1

      assert length(refresh_events(group_id, conversation_id, active_card_2["participant_id"])) ==
               1

      assert {:ok, {"agy", "gemini-4-neon"}} =
               Cmft.latest_worker_session_model(project.id, worker_id, primary_session_id)
    end

    test "ambiguous provider write timeout forces :update across Slack, Feishu, and Lark verify -> deliver so platform rewrites from B back to A",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_ambig_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "Ambiguous Write Recovery", "content" => "Investigate"}
        )

      conversation_id = task["conversation_id"]
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)
      thread_key = ChannelBridge.thread_key(project.id, "worker", worker_id, primary_session_id)
      record_thread!(thread_key, project.id, group_id, conversation_id, device_id)
      source = workspace_source(org, group_id, device_id)

      # Platform already applied B before timing out; usage now switched back to A.
      {:ok, platform_state} =
        Elixir.Agent.start_link(fn ->
          %{
            slack: "Model: codex · model-b",
            feishu: "Model: codex · model-b",
            lark: "Model: codex · model-b"
          }
        end)

      on_exit(fn ->
        if Process.alive?(platform_state), do: Elixir.Agent.stop(platform_state)
      end)

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_ambig_b",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "codex",
                 "model" => "model-b",
                 "at_ms" => 1_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_ambig_a",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "agy",
                 "model" => "model-a",
                 "at_ms" => 2_000,
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)

      # 1. Slack: local payload still holds A, platform holds B, rec has provider_outcome_ambiguous_at
      slack_connect =
        org.salix_tenant_id
        |> create_slack_connect_record!(group_id, worker_id)
        |> Map.put("bot_token", "xoxb-ambig")

      SystemsRuntime.put_env(:salix_im, :slack_req_options,
        plug: fn conn ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          params = decode_slack_body(raw)

          rendered =
            case params["blocks"] do
              b when is_binary(b) -> b
              b when is_list(b) -> Jason.encode!(b)
              _ -> raw
            end

          Elixir.Agent.update(platform_state, &Map.put(&1, :slack, rendered))

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "ok" => true,
              "channel" => params["channel"],
              "ts" => params["ts"]
            })
          )
        end,
        retry: false
      )

      slack_payload_a =
        Map.merge(initial, %{
          "projection" => "slack_task_card",
          "task_id" => "comma_ambig_slack",
          "connect_id" => slack_connect["connect_id"],
          "channel_id" => "C_AMBIG",
          "thread_ts" => "1700000000.000100",
          "message_ts" => "1700000001.000200",
          "lifecycle" => "completed",
          "output" => "Done",
          "model_label" => "agy · model-a",
          "render_repair_required" => false
        })

      slack_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "participant_id" => "prt_ambig_slack",
        "delivery_id" => "dlv_ambig_slack",
        "operation_ref" => "op_ambig_slack",
        "conversation_title" => initial["title"],
        "conversation_status" => "completed",
        "message_seq" => 1,
        "source_actor_type" => "product",
        "message_content" => "Task card model refresh",
        "message_metadata" => %{"task_card_model_refresh" => true},
        "provider_outcome_ambiguous_at" => 1_700_000_000_000,
        "participant_payload" => slack_payload_a
      }

      assert {:missing, :retry_known_task_card_update} =
               Slack.task_card(org.salix_tenant_id, slack_connect, slack_rec, :verify)

      assert {:ok, %{"participant_receipt" => %{"payload" => slack_persisted}}} =
               Slack.task_card(org.salix_tenant_id, slack_connect, slack_rec, :deliver)

      assert slack_persisted["model_label"] == "agy · model-a"
      assert Elixir.Agent.get(platform_state, & &1.slack) =~ "Model: agy · model-a"

      # 2. Feishu & Lark: same verify -> deliver rewrite from B back to A
      feishu_base = start_fake_lark_server!(platform_state, :feishu)
      lark_base = start_fake_lark_server!(platform_state, :lark)

      SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, feishu_base)
      SystemsRuntime.put_env(:salix_im, :lark_api_base_url, lark_base)
      SalixIM.Provider.Feishu.API.reset_token_cache()
      SalixIM.Provider.Lark.API.reset_token_cache()

      for {region, key} <- [{Region.feishu(), :feishu}, {Region.lark(), :lark}] do
        app_id = "cli_ambig_#{key}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

        {:ok, connect} =
          case key do
            :feishu ->
              {:ok, _} =
                SalixStore.FeishuTenantApps.put(%{
                  "tenant_id" => org.salix_tenant_id,
                  "app_id" => app_id,
                  "app_secret" => "sec_ambig",
                  "verification_token" => "tok_ambig"
                })

              ProviderConnects.create_feishu_im_connect(org.salix_tenant_id, group_id, %{
                "app_id" => app_id,
                "app_name" => "Ambig"
              })

            :lark ->
              ProviderConnects.create_lark_im_connect(org.salix_tenant_id, group_id, %{
                "app_id" => app_id,
                "app_secret" => "sec_ambig",
                "verification_token" => "tok_ambig"
              })
          end

        connect = Map.put(connect, "app_secret", "sec_ambig")

        lark_payload_a =
          Map.merge(initial, %{
            "projection" => region.task_card_kind,
            "task_id" => "comma_ambig_#{key}",
            "chat_id" => "oc_ambig",
            "reply_message_id" => "om_src",
            "card_message_id" => "om_card_#{key}",
            "lifecycle" => "completed",
            "output" => "Done",
            "model_label" => "agy · model-a",
            "render_repair_required" => false
          })

        lark_rec = %{
          "agent_group_id" => group_id,
          "conversation_id" => conversation_id,
          "conversation_title" => initial["title"],
          "conversation_status" => "completed",
          "message_seq" => 1,
          "source_actor_type" => "product",
          "message_content" => "Task card model refresh",
          "message_metadata" => %{"task_card_model_refresh" => true},
          "provider_outcome_ambiguous_at" => 1_700_000_000_000,
          "participant_payload" => lark_payload_a
        }

        assert {:missing, expected_replay} = TaskCard.verify(lark_rec, region)
        assert expected_replay == region.replay_card

        assert {:ok, %{"participant_receipt" => %{"payload" => lark_persisted}}} =
                 TaskCard.deliver(connect, lark_rec, region)

        assert lark_persisted["model_label"] == "agy · model-a"
        assert Elixir.Agent.get(platform_state, &Map.get(&1, key)) =~ "Model: agy · model-a"
      end
    end

    test "late Slack initial-post metadata receipt cannot acknowledge unrendered CMFT model",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_meta_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "Late Slack Receipt", "content" => "Do work"}
        )

      conversation_id = task["conversation_id"]
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)
      thread_key = ChannelBridge.thread_key(project.id, "worker", worker_id, primary_session_id)
      record_thread!(thread_key, project.id, group_id, conversation_id, device_id)
      source = workspace_source(org, group_id, device_id)

      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)
      refute Map.has_key?(initial, "model_label")

      slack_unposted =
        Map.merge(initial, %{
          "projection" => "slack_task_card",
          "task_id" => "comma_late_meta",
          "connect_id" => "con_meta",
          "channel_id" => "C_META",
          "thread_ts" => "1700000000.000100",
          "message_ts" => ""
        })

      post_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "participant_id" => "prt_meta",
        "delivery_id" => "dlv_meta",
        "operation_ref" => "op_meta_1",
        "conversation_title" => initial["title"],
        "conversation_status" => "active",
        "message_seq" => 1,
        "source_actor_type" => "system",
        "message_content" => "Task created",
        "message_metadata" => %{},
        "participant_payload" => slack_unposted
      }

      # 1. Initial post rendered with empty model_label -> build metadata + receipt event
      assert {:ok, :post, posted_empty, _rendered} = SlackTaskCard.project(post_rec)
      meta = SlackTaskCard.metadata(post_rec, posted_empty)
      assert is_binary(get_in(meta, ["event_payload", "render_block_id"]))

      envelope = %{
        "event_id" => "Ev_late_1",
        "event" => %{
          "type" => "message_metadata_posted",
          "channel_id" => "C_META",
          "message_ts" => "1700000001.000200",
          "metadata" => meta
        }
      }

      assert {:ok, event} = SlackTaskCard.event(envelope)
      assert is_binary(event["render_block_id"])

      # 2. Before the late metadata receipt arrives, CMFT reports model B
      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_meta_b",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "codex",
                 "model" => "model-b",
                 "at_ms" => 5_000,
                 "input_tokens" => 50,
                 "output_tokens" => 25
               })

      # 3. Late receipt arrives (both new format with render_block_id and legacy without it)
      for receipt_event <- [event, Map.delete(event, "render_block_id")] do
        assert {:ok, %{"participant_receipt" => %{"payload" => acked}}} =
                 SlackTaskCard.accept_event(slack_unposted, post_rec, receipt_event)

        assert acked["message_ts"] == "1700000001.000200"
        assert acked["model_label"] == "codex · model-b"
        assert acked["render_repair_required"] == true

        next_rec = Map.put(post_rec, "participant_payload", acked)
        assert {:ok, :update, desired, rendered} = SlackTaskCard.project(next_rec)
        assert desired["model_label"] == "codex · model-b"
        assert Jason.encode!(rendered) =~ "Model: codex · model-b"
      end
    end

    test "transient :cft_unavailable retries model-refresh deliveries without blocking ordinary message deliveries",
         %{project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_unavail_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "Transient Unavail", "content" => "Do work"}
        )

      conversation_id = task["conversation_id"]
      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)

      # Prime Cache.last_known_member? then force :cft_unavailable
      assert {:ok, {:cmft, _}} = CmftControl.resolve_cmft_project(group_id)
      assert Cache.last_known_member?(group_id)
      SystemsRuntime.put_env(:comma_core, :cmft_control_rpc_timeout_ms, 0)
      Cache.invalidate()

      slack_payload =
        Map.merge(initial, %{
          "projection" => "slack_task_card",
          "task_id" => "comma_unavail_slack",
          "connect_id" => "con_unavail",
          "channel_id" => "C_UNAVAIL",
          "thread_ts" => "1700000000.000100",
          "message_ts" => "1700000001.000200",
          "model_label" => "agy · existing-model",
          "render_repair_required" => false
        })

      refresh_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "conversation_title" => initial["title"],
        "conversation_status" => "active",
        "message_seq" => 1,
        "source_actor_type" => "product",
        "message_content" => "Task card model refresh",
        "message_metadata" => %{"task_card_model_refresh" => true},
        "participant_payload" => slack_payload
      }

      ordinary_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "conversation_title" => initial["title"],
        "conversation_status" => "completed",
        "message_seq" => 2,
        "source_actor_type" => "agent",
        "source_agent_id" => worker_id,
        "message_content" => "Progress update",
        "message_metadata" => %{},
        "participant_payload" => slack_payload
      }

      # Dedicated model-refresh delivery returns retryable error (never swallowed as :noop)
      assert {:error, {:cmft_model_label_unavailable, :cft_unavailable}} =
               SlackTaskCard.project(refresh_rec)

      # Ordinary message delivery stays fail-open and preserves existing model_label
      assert {:ok, :update, ordinary_desired, ordinary_rendered} =
               SlackTaskCard.project(ordinary_rec)

      assert ordinary_desired["model_label"] == "agy · existing-model"
      assert Jason.encode!(ordinary_rendered) =~ "Model: agy · existing-model"

      for region <- [Region.feishu(), Region.lark()] do
        lark_payload =
          Map.merge(initial, %{
            "projection" => region.task_card_kind,
            "task_id" => "comma_unavail_#{region.provider}",
            "chat_id" => "oc_unavail",
            "reply_message_id" => "om_src",
            "card_message_id" => "om_card",
            "model_label" => "agy · existing-model",
            "render_repair_required" => false
          })

        assert {:error, {:cmft_model_label_unavailable, :cft_unavailable}} =
                 TaskCard.project(
                   Map.put(refresh_rec, "participant_payload", lark_payload),
                   region
                 )

        assert {:ok, :update, l_desired, l_rendered} =
                 TaskCard.project(
                   Map.put(ordinary_rec, "participant_payload", lark_payload),
                   region
                 )

        assert l_desired["model_label"] == "agy · existing-model"
        assert Jason.encode!(l_rendered) =~ "Model: agy · existing-model"
      end
    end

    test "transient participant_reader {:error, :unavailable} retries refresh deliveries and recovers cleanly while :not_found stays :passthrough",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_part_unavail_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "Participant Read Unavail", "content" => "Do work"}
        )

      conversation_id = task["conversation_id"]
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)
      thread_key = ChannelBridge.thread_key(project.id, "worker", worker_id, primary_session_id)
      record_thread!(thread_key, project.id, group_id, conversation_id, device_id)
      source = workspace_source(org, group_id, device_id)

      # Ensure CmftControl.resolve_cmft_project(group_id) succeeds for real
      assert {:ok, {:cmft, _}} = CmftControl.resolve_cmft_project(group_id)

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_part_b",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => thread_key,
                 "runtime" => "codex",
                 "model" => "model-b",
                 "at_ms" => 5_000,
                 "input_tokens" => 50,
                 "output_tokens" => 25
               })

      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)
      primary_pid = initial["primary_worker_participant_id"]

      # Direct :not_found check -> :passthrough (never retries forever)
      assert :passthrough ==
               ChannelBridge.resolve_reported_worker_model_label(
                 group_id,
                 conversation_id,
                 primary_pid,
                 participant_reader: fn _g, _c, _p -> {:error, :not_found} end
               )

      {:ok, reader_mode} = Elixir.Agent.start_link(fn -> :unavailable end)

      {:ok, platform_state} =
        Elixir.Agent.start_link(fn ->
          %{
            slack: "Model: agy · model-a",
            feishu: "Model: agy · model-a",
            lark: "Model: agy · model-a"
          }
        end)

      on_exit(fn ->
        if Process.alive?(reader_mode), do: Elixir.Agent.stop(reader_mode)
        if Process.alive?(platform_state), do: Elixir.Agent.stop(platform_state)
        :persistent_term.erase({__MODULE__, :participant_reader_mode})
      end)

      :persistent_term.put({__MODULE__, :participant_reader_mode}, reader_mode)
      SystemsRuntime.put_env(:salix_im, :cmft_model_label_mod, __MODULE__.ParticipantReaderProxy)

      slack_connect =
        org.salix_tenant_id
        |> create_slack_connect_record!(group_id, worker_id)
        |> Map.put("bot_token", "xoxb-part")

      SystemsRuntime.put_env(:salix_im, :slack_req_options,
        plug: fn conn ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          params = decode_slack_body(raw)

          rendered =
            case params["blocks"] do
              b when is_binary(b) -> b
              b when is_list(b) -> Jason.encode!(b)
              _ -> raw
            end

          Elixir.Agent.update(platform_state, &Map.put(&1, :slack, rendered))

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "ok" => true,
              "channel" => params["channel"],
              "ts" => params["ts"]
            })
          )
        end,
        retry: false
      )

      feishu_base = start_fake_lark_server!(platform_state, :feishu)
      lark_base = start_fake_lark_server!(platform_state, :lark)
      SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, feishu_base)
      SystemsRuntime.put_env(:salix_im, :lark_api_base_url, lark_base)
      SalixIM.Provider.Feishu.API.reset_token_cache()
      SalixIM.Provider.Lark.API.reset_token_cache()

      lark_connects =
        for {region, key} <- [{Region.feishu(), :feishu}, {Region.lark(), :lark}] do
          app_id = "cli_part_#{key}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

          {:ok, connect} =
            case key do
              :feishu ->
                {:ok, _} =
                  SalixStore.FeishuTenantApps.put(%{
                    "tenant_id" => org.salix_tenant_id,
                    "app_id" => app_id,
                    "app_secret" => "sec_part",
                    "verification_token" => "tok_part"
                  })

                ProviderConnects.create_feishu_im_connect(org.salix_tenant_id, group_id, %{
                  "app_id" => app_id,
                  "app_name" => "PartTest"
                })

              :lark ->
                ProviderConnects.create_lark_im_connect(org.salix_tenant_id, group_id, %{
                  "app_id" => app_id,
                  "app_secret" => "sec_part",
                  "verification_token" => "tok_part"
                })
            end

          {region, key, Map.put(connect, "app_secret", "sec_part")}
        end

      slack_payload_a =
        Map.merge(initial, %{
          "projection" => "slack_task_card",
          "task_id" => "comma_part_slack",
          "connect_id" => slack_connect["connect_id"],
          "channel_id" => "C_PART",
          "thread_ts" => "1700000000.000100",
          "message_ts" => "1700000001.000200",
          "model_label" => "agy · model-a",
          "render_repair_required" => false
        })

      slack_refresh_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "participant_id" => "prt_part_slack",
        "delivery_id" => "dlv_part_slack",
        "operation_ref" => "op_part_slack",
        "conversation_title" => initial["title"],
        "conversation_status" => "active",
        "message_seq" => 1,
        "source_actor_type" => "product",
        "message_content" => "Task card model refresh",
        "message_metadata" => %{"task_card_model_refresh" => true},
        "participant_payload" => slack_payload_a
      }

      slack_ordinary_rec = %{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "conversation_title" => initial["title"],
        "conversation_status" => "completed",
        "message_seq" => 2,
        "source_actor_type" => "agent",
        "source_agent_id" => worker_id,
        "message_content" => "Done",
        "message_metadata" => %{},
        "participant_payload" => slack_payload_a
      }

      # 1. During participant_reader {:error, :unavailable}:
      #    dedicated refresh returns retryable error; ordinary delivery stays fail-open with old model A
      assert {:error, {:cmft_model_label_unavailable, :unavailable}} =
               Slack.task_card(org.salix_tenant_id, slack_connect, slack_refresh_rec, :deliver)

      assert {:ok, :update, ord_slack, ord_slack_rendered} =
               SlackTaskCard.project(slack_ordinary_rec)

      assert ord_slack["model_label"] == "agy · model-a"
      assert Jason.encode!(ord_slack_rendered) =~ "Model: agy · model-a"

      lark_recs =
        for {region, key, connect} <- lark_connects do
          lark_payload_a =
            Map.merge(initial, %{
              "projection" => region.task_card_kind,
              "task_id" => "comma_part_#{key}",
              "chat_id" => "oc_part",
              "reply_message_id" => "om_src",
              "card_message_id" => "om_card_part_#{key}",
              "model_label" => "agy · model-a",
              "render_repair_required" => false
            })

          refresh_rec = Map.put(slack_refresh_rec, "participant_payload", lark_payload_a)
          ordinary_rec = Map.put(slack_ordinary_rec, "participant_payload", lark_payload_a)

          assert {:error, {:cmft_model_label_unavailable, :unavailable}} =
                   TaskCard.deliver(connect, refresh_rec, region)

          assert {:ok, :update, ord_lark, ord_lark_rendered} =
                   TaskCard.project(ordinary_rec, region)

          assert ord_lark["model_label"] == "agy · model-a"
          assert Jason.encode!(ord_lark_rendered) =~ "Model: agy · model-a"

          {region, key, connect, refresh_rec}
        end

      # 2. Participant read recovers -> same refresh delivery updates platform A -> B with B receipt
      Elixir.Agent.update(reader_mode, fn _ -> :real end)

      assert {:ok, %{"participant_receipt" => %{"payload" => slack_persisted}}} =
               Slack.task_card(org.salix_tenant_id, slack_connect, slack_refresh_rec, :deliver)

      assert slack_persisted["model_label"] == "codex · model-b"
      assert Elixir.Agent.get(platform_state, & &1.slack) =~ "Model: codex · model-b"

      for {region, key, connect, refresh_rec} <- lark_recs do
        assert {:ok, %{"participant_receipt" => %{"payload" => lark_persisted}}} =
                 TaskCard.deliver(connect, refresh_rec, region)

        assert lark_persisted["model_label"] == "codex · model-b"
        assert Elixir.Agent.get(platform_state, &Map.get(&1, key)) =~ "Model: codex · model-b"
      end
    end

    test "ordinary CMFT card delivery never overwrites reported label B with config A on {:error, :cft_unavailable} or {:ok, nil}, and updates to C on new reported usage",
         %{org: org, project: project, router: router, worker_id: worker_id} do
      device_id = "dvc_ws_ord_cmft_1"
      project = enable_workspace_cmft!(project, device_id)
      group_id = project.salix_group_id
      router_id = router.salix_agent_id

      # Configure explicit CMFT workspace config model A (`claude · config-a`).
      project =
        project
        |> Ecto.Changeset.change(cmft_config: %{"runtime" => "claude", "model" => "config-a"})
        |> BridgeForTeams.Repo.update!()

      Cache.reset_all()

      {:ok, task} =
        SalixCluster.TaskSchedules.create_task_conversation(
          group_id,
          router_id,
          worker_id,
          %{"title" => "CMFT Ordinary Delivery Preservation", "content" => "Investigate"}
        )

      conversation_id = task["conversation_id"]
      {:ok, conv_record} = Conversations.get_group_conversation_record(group_id, conversation_id)
      {:ok, initial} = TaskCardProjection.initial_payload(conv_record)
      assert initial["model_label"] == "claude · config-a"

      # Card already shows previously reported label B (`agy · reported-b`).
      card_b =
        Map.merge(initial, %{
          "projection" => "slack_task_card",
          "task_id" => "comma_cmft_ord_1",
          "connect_id" => "con_cmft_ord",
          "channel_id" => "C_CMFT_ORD",
          "thread_ts" => "1700000000.000100",
          "message_ts" => "1700000001.000200",
          "model_label" => "agy · reported-b",
          "render_repair_required" => false
        })

      ordinary_rec = fn seq, content ->
        %{
          "agent_group_id" => group_id,
          "conversation_id" => conversation_id,
          "conversation_title" => initial["title"],
          "conversation_status" => "active",
          "message_seq" => seq,
          "source_actor_type" => "agent",
          "source_agent_id" => worker_id,
          "message_content" => content,
          "message_metadata" => %{},
          "participant_payload" => card_b
        }
      end

      # 1. Usage lookup returns {:ok, nil} (no usage rows yet) -> MUST preserve B (not config A).
      assert {:ok, {:cmft, _}} = CmftControl.resolve_cmft_project(group_id)

      assert {:ok, _action, desired_nil, _rendered} =
               SlackTaskCard.project(ordinary_rec.(1, "Progress 1"))

      assert desired_nil["model_label"] == "agy · reported-b"

      # 2. Usage / CMFT lookup returns {:error, :cft_unavailable} -> MUST preserve B (not config A).
      assert Cache.last_known_member?(group_id)
      SystemsRuntime.put_env(:comma_core, :cmft_control_rpc_timeout_ms, 0)
      Cache.invalidate()

      assert {:ok, _action, desired_err, _rendered} =
               SlackTaskCard.project(ordinary_rec.(1, "Progress 2"))

      assert desired_err["model_label"] == "agy · reported-b"

      SystemsRuntime.delete_env(:comma_core, :cmft_control_rpc_timeout_ms)
      Cache.reset_all()

      # 3. New reported usage C arrives -> ordinary delivery updates card B -> C.
      primary_session_id = primary_worker_session_id!(group_id, conversation_id, worker_id)
      source = workspace_source(org, group_id, device_id)

      assert :ok =
               CmftRuntimeEvents.usage(source, %{
                 "id" => "turn_ord_c_1",
                 "project_id" => project.id,
                 "agent_id" => worker_id,
                 "cft_session_id" => primary_session_id,
                 "thread_key" => "cmft:worker:" <> primary_session_id,
                 "runtime" => "codex",
                 "model" => "reported-c",
                 "at_ms" => SystemsClock.system_time(:millisecond),
                 "input_tokens" => 10,
                 "output_tokens" => 5
               })

      assert {:ok, :update, desired_c, rendered_c} =
               SlackTaskCard.project(ordinary_rec.(1, "Progress 3"))

      assert desired_c["model_label"] == "codex · reported-c"
      assert Jason.encode!(rendered_c) =~ "Model: codex · reported-c"
    end
  end

  defmodule ParticipantReaderProxy do
    def resolve_reported_worker_model_label(group_id, conversation_id, primary_pid) do
      mode =
        :persistent_term.get({CommaWeb.CmftTaskCardModelLabelTest, :participant_reader_mode})
        |> Elixir.Agent.get(& &1)

      reader =
        case mode do
          :unavailable -> fn _g, _c, _p -> {:error, :unavailable} end
          :real -> &SalixIM.Conversations.get_group_conversation_participant/3
        end

      CommaWeb.ChannelBridge.resolve_reported_worker_model_label(
        group_id,
        conversation_id,
        primary_pid,
        participant_reader: reader
      )
    end
  end

  defp enable_workspace_cmft!(project, device_id) do
    project =
      project
      |> Ecto.Changeset.change(
        execution_mode: "cmft",
        cmft_workspace_device_id: device_id,
        cmft_workspace_mode: "full"
      )
      |> BridgeForTeams.Repo.update!()

    Cache.reset_all()
    project
  end

  defp primary_worker_session_id!(group_id, conversation_id, worker_id) do
    {:ok, %{"participant_id" => participant_id}} =
      ConversationServer.get_group_conversation_primary_worker_identity(
        group_id,
        conversation_id,
        worker_id
      )

    {:ok, participant} =
      Conversations.get_group_conversation_participant(group_id, conversation_id, participant_id)

    get_in(participant, ["payload", "session_id"])
  end

  defp record_thread!(thread_key, project_id, group_id, conversation_id, device_id) do
    assert :ok =
             CmftControl.record_channel_thread(thread_key, project_id, group_id, %{
               conversation_id: conversation_id,
               last_source_message_id: "msg_src_" <> thread_key,
               last_trusted_origin: %{"conversation_id" => conversation_id},
               last_station_id: device_id
             })
  end

  defp workspace_source(org, group_id, device_id) do
    {:workspace, %{tenant_id: org.salix_tenant_id, group_id: group_id, device_id: device_id}}
  end

  defp add_slack_card!(
         group_id,
         conversation_id,
         initial,
         connect_id,
         channel_id,
         thread_ts,
         extra
       ) do
    target = %{
      "provider" => "slack",
      "projection" => "slack_task_card",
      "connect_id" => connect_id,
      "channel_id" => channel_id,
      "thread_ts" => thread_ts
    }

    attrs =
      ProviderConversationInput.provider_participant(target, %{
        "role_label" => "task_card",
        "notification_filter" => %{"messages" => "all", "statuses" => "all"},
        "payload" => Map.merge(initial, extra)
      })

    {:ok, participant} =
      ConversationServer.ensure_group_conversation_provider_participant(
        group_id,
        conversation_id,
        attrs
      )

    participant
  end

  defp refresh_events(group_id, conversation_id, participant_id) do
    {:ok, messages} =
      Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 100)

    Enum.filter(messages, fn msg ->
      get_in(msg, ["metadata", "task_card_model_refresh"]) == true and
        participant_id in List.wrap(get_in(msg, ["delivery_filter", "participant_ids"]))
    end)
  end

  defp delivery_rec(group_id, conversation_id, payload, msg) do
    %{
      "agent_group_id" => group_id,
      "conversation_id" => conversation_id,
      "conversation_title" => payload["title"],
      "conversation_status" => payload["lifecycle"],
      "message_seq" => msg["seq"],
      "source_actor_type" => msg["actor_type"],
      "message_content" => msg["content"],
      "message_metadata" => msg["metadata"],
      "participant_payload" => payload
    }
  end

  defmodule FakeLarkCardPlug do
    def init(opts), do: opts

    def call(conn, {platform_state, key}) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      body =
        case conn.path_info do
          ["open-apis", "auth", "v3", "tenant_access_token", "internal"] ->
            %{"code" => 0, "tenant_access_token" => "t-ambig", "expire" => 7200}

          ["open-apis", "bot", "v3", "info"] ->
            %{"code" => 0, "bot" => %{"app_name" => "Ambig", "open_id" => "ou_bot"}}

          ["open-apis", "tenant", "v2", "tenant", "query"] ->
            %{"code" => 0, "data" => %{"tenant" => %{"name" => "Ambig"}}}

          ["open-apis", "im", "v1", "messages", _msg_id] ->
            Elixir.Agent.update(platform_state, &Map.put(&1, key, raw))
            %{"code" => 0, "data" => %{}}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(body))
    end
  end

  defp start_fake_lark_server!(platform_state, key) do
    pid =
      start_supervised!(
        {Bandit,
         plug: {FakeLarkCardPlug, {platform_state, key}},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: {:fake_lark_server, key, SystemsRuntime.Proc.unique_integer([:positive])}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/open-apis"
  end

  defp decode_slack_body(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = body} -> body
      _ -> URI.decode_query(raw)
    end
  end

  defp create_slack_connect_record!(tenant_id, group_id, worker_id) do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, pending} =
      ProviderConnects.create_slack_im_connect(tenant_id, group_id, %{
        "app_id" => "A#{suffix}",
        "client_id" => "client-#{suffix}",
        "client_secret" => "secret-#{suffix}",
        "signing_secret" => "signing-#{suffix}",
        "inbound_agent_id" => worker_id
      })

    {:ok, connected} =
      ProviderConnects.complete_slack_im_connect_oauth(pending, %{
        "bot_token" => "xoxb-#{suffix}",
        "bot_user_id" => "B#{suffix}",
        "workspace_id" => "T#{suffix}",
        "workspace_name" => "Test Workspace",
        "enterprise_id" => ""
      })

    connected
  end

  defp insert_org!(slug) do
    {:ok, %{"tenant_id" => tenant_id}} = Salix.Control.Tenants.create(%{"name" => "Org #{slug}"})

    %Organization{}
    |> Organization.changeset(%{
      name: "Org #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      billing_account_id: SystemsRuntime.Proc.uuid(),
      salix_tenant_id: tenant_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_project!(org, slug) do
    {:ok, %{"group_id" => group_id}} =
      Salix.Control.Groups.create(%{"name" => "Swarm #{slug}"}, org.salix_tenant_id)

    %Project{}
    |> Project.changeset(%{
      org_id: org.id,
      name: "Swarm #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      salix_group_id: group_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_router_agent!(org, project) do
    {:ok, %{"agent_id" => salix_agent_id}} =
      SalixAgent.AgentControl.create(
        %{"name" => "Router", "role" => "router", "group_id" => project.salix_group_id},
        org.salix_tenant_id
      )

    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(project.salix_group_id), fn group ->
        Map.put(group, "router_agent_id", salix_agent_id)
      end)

    %Agent{}
    |> Agent.changeset(%{
      project_id: project.id,
      salix_agent_id: salix_agent_id,
      name: "Router",
      role: "router"
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_worker!(org, project, name) do
    {:ok, %{"agent_id" => agent_id}} =
      SalixAgent.AgentControl.create(
        %{"name" => name, "role" => "worker", "group_id" => project.salix_group_id},
        org.salix_tenant_id
      )

    %Agent{}
    |> Agent.changeset(%{
      project_id: project.id,
      salix_agent_id: agent_id,
      name: name,
      role: "worker"
    })
    |> BridgeForTeams.Repo.insert!()

    agent_id
  end
end
