defmodule SalixIM.SuggestionTargetTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{
    ConversationInput,
    ConversationParticipantPGStore,
    ConversationPGStore,
    ConversationPlacement,
    Conversations,
    ConversationServer,
    SuggestionTarget,
    TaskConversationInput
  }

  alias SalixStore.{Ids, S3}

  defmodule AgentDelivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(_agent, _payload, _opts), do: {:ok, :queued}
  end

  defmodule FakeSessionActivity do
    @behaviour SalixIM.Ports.SessionActivity

    def reset do
      SystemsRuntime.put_env(:salix_im, :suggestion_target_test_activity, %{})
    end

    def put(agent_id, session_id, result) do
      current = SystemsRuntime.get_env(:salix_im, :suggestion_target_test_activity, %{})

      SystemsRuntime.put_env(
        :salix_im,
        :suggestion_target_test_activity,
        Map.put(current, {agent_id, session_id}, result)
      )
    end

    @impl true
    def get(agent_id, session_id) do
      case SystemsRuntime.get_env(:salix_im, :suggestion_target_test_activity, %{}) do
        %{{^agent_id, ^session_id} => fun} when is_function(fun, 0) -> fun.()
        %{{^agent_id, ^session_id} => result} -> result
        _other -> {:error, :not_found}
      end
    end

    @impl true
    def subscribe(_agent_id, _session_id), do: :ok

    @impl true
    def unsubscribe(_agent_id, _session_id), do: :ok
  end

  setup do
    previous =
      [
        {:salix_store, :s3_backend, SystemsRuntime.get_env(:salix_store, :s3_backend)}
      ] ++
        for key <- [
              :conversation_placement,
              :agent_delivery_mod,
              :session_activity_mod,
              :suggestion_target_test_activity
            ],
            do: {:salix_im, key, SystemsRuntime.get_env(:salix_im, key)}

    SalixIM.TestSupport.Fleet.stop_all!()
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)

    SystemsRuntime.put_env(
      :salix_im,
      :conversation_placement,
      ConversationPlacement.LocalFleet
    )

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, AgentDelivery)
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, FakeSessionActivity)
    FakeSessionActivity.reset()
    start_supervised!(S3.Fake)

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group, %{"name" => "SuggestionTarget"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Router",
        "role" => "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Worker",
        "role" => "worker"
      })

    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(group), fn current ->
        Map.put(current, "router_agent_id", router["agent_id"])
      end)

    %{tenant: tenant, group: group, router: router, worker: worker}
  end

  describe "classify_message/2 3-bucket contract" do
    test "skips bookkeeping app events, pure [[comma-context]], and standalone milestones" do
      conv = %{"conversation_id" => "cnv_1", "kind" => "agent_task", "status" => "active"}

      for event_type <- ~w(provider.status provider.output message.redelivery) do
        assert SuggestionTarget.classify_message(
                 %{
                   "message_id" => "m_#{event_type}",
                   "kind" => "app_event",
                   "actor_type" => "system",
                   "metadata" => %{"event_type" => event_type},
                   "content" => []
                 },
                 conv
               ) == :skip
      end

      assert SuggestionTarget.classify_message(
               %{
                 "message_id" => "m_ctx",
                 "kind" => "message",
                 "actor_type" => "user",
                 "content" => [%{"type" => "text", "text" => "[[comma-context]]\nhidden note"}]
               },
               conv
             ) == :skip

      assert SuggestionTarget.classify_message(
               %{
                 "message_id" => "m_mile",
                 "kind" => "message",
                 "actor_type" => "agent",
                 "content" => [%{"type" => "milestone", "title" => "Compiled"}]
               },
               conv
             ) == :skip

      assert SuggestionTarget.classify_message(
               %{
                 "message_id" => "m_reply",
                 "kind" => "message",
                 "actor_type" => "agent",
                 "content" => [
                   %{"type" => "text", "text" => "Done."},
                   %{"type" => "file", "path" => "/report.pdf"}
                 ]
               },
               conv
             ) == :candidate

      assert SuggestionTarget.classify_message(
               %{
                 "message_id" => "m_station_reply",
                 "kind" => "message",
                 "actor_type" => "agent",
                 "metadata" => %{
                   "kind" => "station_task",
                   "device_id" => "dev_1",
                   "session" => "ember:c-1"
                 },
                 "content" => [%{"type" => "text", "text" => "Sandbox build passed."}]
               },
               conv
             ) == :candidate

      assert SuggestionTarget.classify_message(
               %{
                 "message_id" => "m_station_milestone_only",
                 "kind" => "message",
                 "actor_type" => "agent",
                 "metadata" => %{
                   "kind" => "station_task",
                   "device_id" => "dev_1",
                   "session" => "ember:c-1"
                 },
                 "content" => [%{"type" => "milestone", "title" => "Ran tests"}]
               },
               conv
             ) == :skip

      assert SuggestionTarget.classify_message(
               %{
                 "message_id" => "m_mini_app_deploy",
                 "kind" => "message",
                 "actor_type" => "agent",
                 "metadata" => %{
                   "kind" => "mini_app_deploy",
                   "device_id" => "dev_1",
                   "session" => "ember:c-1"
                 },
                 "content" => [
                   %{"type" => "text", "text" => "Deployed billing dashboard v2."},
                   %{"type" => "mini_app", "app_id" => "app_1", "name" => "Billing"}
                 ]
               },
               conv
             ) == :candidate
    end

    test "fails closed on control metadata, unknown message_type/kind/blocks, and context-prefixed watch messages" do
      conv = %{"conversation_id" => "cnv_1", "kind" => "agent_task", "status" => "active"}

      barriers = [
        %{
          "message_id" => "m_user_img",
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "image", "path" => "/uploads/shot.png"}]
        },
        %{
          "message_id" => "m_user_file",
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "file", "path" => "/uploads/spec.pdf"}]
        },
        %{
          "message_id" => "m_watch_stopped",
          "kind" => "message",
          "actor_type" => "system",
          "metadata" => %{"message_type" => "task_worker_stopped"},
          "content" => [%{"type" => "text", "text" => "Worker stopped."}]
        },
        %{
          "message_id" => "m_watch_context_prefix",
          "kind" => "message",
          "actor_type" => "system",
          "metadata" => %{"message_type" => "task_worker_stopped"},
          "content" => [%{"type" => "text", "text" => "[[comma-context]]\nWorker stopped."}]
        },
        %{
          "message_id" => "m_unknown_message_type",
          "kind" => "message",
          "actor_type" => "agent",
          "metadata" => %{"message_type" => "future_control_notice"},
          "content" => [%{"type" => "text", "text" => "Future control note."}]
        },
        %{
          "message_id" => "m_station_cannot_start",
          "kind" => "message",
          "actor_type" => "agent",
          "metadata" => %{
            "kind" => "station_task",
            "device_id" => "dev_1",
            "session" => "ember:c-1",
            "message_type" => "task_run_blocked",
            "task_run_blocked" => %{"error" => "provider quota exhausted"}
          },
          "content" => [%{"type" => "text", "text" => "Could not start the model."}]
        },
        %{
          "message_id" => "m_unknown_metadata_kind",
          "kind" => "message",
          "actor_type" => "agent",
          "metadata" => %{"kind" => "future_notice"},
          "content" => [%{"type" => "text", "text" => "Future kind note."}]
        },
        %{
          "message_id" => "m_unknown_block",
          "kind" => "message",
          "actor_type" => "agent",
          "content" => [
            %{"type" => "text", "text" => "Pick an action."},
            %{"type" => "future_interactive_widget", "id" => "w1"}
          ]
        },
        %{
          "message_id" => "m_sandbox",
          "kind" => "message",
          "actor_type" => "agent",
          "metadata" => %{"kind" => "sandbox_notice"},
          "content" => [%{"type" => "text", "text" => "Sandbox disconnected."}]
        },
        %{
          "message_id" => "m_cloud_vm",
          "kind" => "message",
          "actor_type" => "agent",
          "metadata" => %{"kind" => "cloud_vm_notice"},
          "content" => [%{"type" => "text", "text" => "Cloud VM cutover."}]
        },
        %{
          "message_id" => "m_brief",
          "kind" => "message",
          "actor_type" => "agent",
          "client_request_id" => "delegate-task-cnv_1",
          "content" => [%{"type" => "text", "text" => "Build it."}]
        },
        %{
          "message_id" => "m_question",
          "kind" => "message",
          "actor_type" => "agent",
          "content" => [
            %{"type" => "text", "text" => "Pick one."},
            %{
              "type" => "question",
              "prompt" => "Pick one?",
              "choices" => [%{"id" => "a", "label" => "A"}]
            }
          ]
        },
        %{
          "message_id" => "m_in_platform",
          "kind" => "message",
          "actor_type" => "system",
          "platform_message" => %{
            "provider" => "telegram",
            "role" => "user",
            "content" => [%{"type" => "text", "text" => "Ping from Telegram"}]
          },
          "content" => []
        },
        %{
          "message_id" => "m_out_platform",
          "kind" => "app_event",
          "actor_type" => "system",
          "platform_message" => %{
            "provider" => "telegram",
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => "Pong to Telegram"}]
          },
          "content" => []
        },
        %{
          "message_id" => "m_future_kind",
          "kind" => "future_control_event",
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "Unknown future kind"}]
        }
      ]

      for barrier <- barriers do
        assert SuggestionTarget.classify_message(barrier, conv) == :barrier,
               "expected #{barrier["message_id"]} to be :barrier"
      end
    end
  end

  describe "resolve/3 tail skips vs barriers on real Conversations" do
    test "skips trailing [[comma-context]] and standalone milestone and returns capped window",
         ctx do
      chat_id = create_user_chat(ctx, "Home")
      reply = append_agent_message(ctx, chat_id, ctx.router["agent_id"], "Reply A.")
      reply_id = reply["message_id"]
      reply_seq = reply["seq"]

      append_message(ctx, chat_id, %{
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "user-1",
        "content" => [%{"type" => "text", "text" => "[[comma-context]]\nUI context"}]
      })

      append_message(ctx, chat_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router["agent_id"],
        "content" => [%{"type" => "milestone", "title" => "Checked status"}]
      })

      assert {:ok,
              %{
                status: :ready,
                target_message_id: ^reply_id,
                target_seq: ^reply_seq,
                messages: window_messages
              }} = SuggestionTarget.resolve(ctx.group, chat_id)

      assert List.last(window_messages)["message_id"] == reply_id
    end

    test "blocks on real system task_worker_stopped watch message (never resurrects prior reply)",
         ctx do
      task_id = create_task(ctx, "Watch Barrier Task")
      {_user_pid, router_pid, _worker_pid} = task_participants(ctx, task_id)

      worker_reply = append_agent_message(ctx, task_id, ctx.worker["agent_id"], "Worker reply A.")
      worker_reply_id = worker_reply["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^worker_reply_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      send_system_watch_message!(ctx, task_id, router_pid, "task_worker_stopped")

      assert {:ok, %{status: :ready, target_message_id: nil, messages: []}} =
               SuggestionTarget.resolve(ctx.group, task_id)
    end

    test "blocks on projected inbound platform_message, outbound platform_message, and media-only user turn",
         ctx do
      chat_id = create_user_chat(ctx, "Home Platform")
      router_pid = first_agent_participant_id(ctx.group, chat_id, ctx.router["agent_id"])

      reply_b = append_agent_message(ctx, chat_id, ctx.router["agent_id"], "Reply B.")
      reply_b_id = reply_b["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^reply_b_id}} =
               SuggestionTarget.resolve(ctx.group, chat_id)

      # Write inbound platform message via real provider_input path and confirm projection.
      assert {:ok, _} =
               ConversationServer.append_provider_input(
                 ctx.group,
                 chat_id,
                 router_pid,
                 "tg-in-1",
                 %{
                   content: "internal prompt",
                   role: "user",
                   trusted_origin: %{
                     "provider" => "telegram",
                     "source_actor_type" => "provider_user",
                     "source_text" => "User replied on Telegram"
                   }
                 },
                 %{"provider" => "telegram"}
               )

      {:ok, %{"messages" => page_msgs}} =
        Conversations.list_group_conversation_message_page(ctx.group, chat_id, limit: 10)

      assert %{"platform_message" => %{"provider" => "telegram", "role" => "user"}} =
               List.last(page_msgs)

      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, chat_id)

      # Outbound platform_message blocks Reply C.
      reply_c = append_agent_message(ctx, chat_id, ctx.router["agent_id"], "Reply C.")
      reply_c_id = reply_c["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^reply_c_id}} =
               SuggestionTarget.resolve(ctx.group, chat_id)

      assert {:ok, _} =
               ConversationServer.append_platform_message(
                 ctx.group,
                 chat_id,
                 %{
                   "provider" => "telegram",
                   "role" => "assistant",
                   "content" => [%{"type" => "text", "text" => "Sent to Telegram"}]
                 },
                 "plat-out-1"
               )

      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, chat_id)

      # Media-only user message blocks Reply D.
      reply_d = append_agent_message(ctx, chat_id, ctx.router["agent_id"], "Reply D.")
      reply_d_id = reply_d["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^reply_d_id}} =
               SuggestionTarget.resolve(ctx.group, chat_id)

      append_message(ctx, chat_id, %{
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "user-1",
        "content" => [
          %{"type" => "image", "path" => "/uploads/screenshot.png", "file_name" => "shot.png"}
        ]
      })

      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, chat_id)
    end

    test "skips provider.status bookkeeping app_event after Worker reply when Task transitions to ready_for_review",
         ctx do
      task_id = create_task(ctx, "Provider Linked Task")

      assert {:ok, _provider_participant} =
               ConversationServer.ensure_group_conversation_provider_participant(
                 ctx.group,
                 task_id,
                 %{
                   "actor_type" => "provider",
                   "provider" => "bft",
                   "target_key" => "bft",
                   "role_label" => "bridge_for_teams",
                   "state" => "active",
                   "notification_filter" => %{"messages" => "none", "statuses" => "all"},
                   "payload" => %{"surface" => "dashboard"}
                 }
               )

      worker_reply =
        append_agent_message(ctx, task_id, ctx.worker["agent_id"], "PR is ready for review.")

      worker_reply_id = worker_reply["message_id"]

      assert {:ok, %{"status" => "ready_for_review"}} =
               ConversationServer.update_group_conversation(ctx.group, task_id, %{
                 "status" => "ready_for_review"
               })

      {:ok, %{"messages" => msgs}} =
        Conversations.list_group_conversation_message_page(ctx.group, task_id, limit: 10)

      assert %{"kind" => "app_event", "metadata" => %{"event_type" => "provider.status"}} =
               List.last(msgs)

      assert {:ok, %{status: :ready, target_message_id: ^worker_reply_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)
    end
  end

  describe "resolve/3 Task Router addressing and historical/55th-member Worker slots" do
    test "handles Worker replies, Router mentions/filters, delegator label, ended Task, and inactive 58th slot",
         ctx do
      task_id = create_task(ctx, "Addressing Task")
      {user_pid, _router_pid, worker_pid} = task_participants(ctx, task_id)

      # Initial brief blocks suggestions.
      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # Worker reply in active Task is allowed.
      worker_msg = append_agent_message(ctx, task_id, ctx.worker["agent_id"], "Worker done.")
      worker_msg_id = worker_msg["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^worker_msg_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # Router default broadcast in active Task is blocked (including when role_label is delegator).
      append_agent_message(ctx, task_id, ctx.router["agent_id"], "Router check-in.")

      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # Router explicitly mentioning the human user in active Task is allowed.
      router_to_user =
        append_message(ctx, task_id, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router["agent_id"],
          "mentions" => %{"participant_ids" => [user_pid]},
          "content" => [%{"type" => "text", "text" => "Hey user, ready to review?"}]
        })

      router_to_user_id = router_to_user["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^router_to_user_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # Router with delivery_filter: [] (human-only) in active Task is allowed.
      router_empty_filter =
        append_message(ctx, task_id, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router["agent_id"],
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "FYI for you only."}]
        })

      router_empty_filter_id = router_empty_filter["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^router_empty_filter_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # Disjoint delivery_filter [worker] and mentions [user] has empty intersection -> allowed.
      router_disjoint =
        append_message(ctx, task_id, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router["agent_id"],
          "delivery_filter" => %{"participant_ids" => [worker_pid]},
          "mentions" => %{"participant_ids" => [user_pid]},
          "content" => [%{"type" => "text", "text" => "Disjoint intersection."}]
        })

      router_disjoint_id = router_disjoint["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^router_disjoint_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # Router explicitly mentioning Worker in active Task is blocked.
      append_message(ctx, task_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router["agent_id"],
        "mentions" => %{"participant_ids" => [worker_pid]},
        "content" => [%{"type" => "text", "text" => "Worker, run tests."}]
      })

      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # Add 55 human users + a secondary Worker slot past page 1, then retire that slot.
      for idx <- 1..55 do
        insert_participant!(ctx.group, task_id, %{
          "participant_id" => Ids.new_participant_id(),
          "actor_type" => "user",
          "user_id" => "member-#{idx}",
          "role_label" => "user",
          "state" => "active"
        })
      end

      historical_worker_pid = Ids.new_participant_id()

      insert_participant!(ctx.group, task_id, %{
        "participant_id" => historical_worker_pid,
        "actor_type" => "agent",
        "agent_id" => ctx.worker["agent_id"],
        "role_label" => "worker",
        "target_key" => "slot-2",
        "state" => "active"
      })

      SalixIM.TestSupport.Fleet.stop_all!()

      # Router addresses the 58th Worker slot, which then goes inactive -> O(1) lookup catches it.
      append_message(ctx, task_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router["agent_id"],
        "mentions" => %{"participant_ids" => [historical_worker_pid]},
        "content" => [%{"type" => "text", "text" => "Old worker slot follow-up."}]
      })

      set_participant_state!(ctx.group, task_id, historical_worker_pid, "inactive")

      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      # End the Task: default Router reply is allowed, but explicit @Worker is still blocked.
      {:ok, current} = Conversations.get_group_conversation(ctx.group, task_id)

      assert {:ok, %{"status" => "completed"}} =
               ConversationServer.set_task_status(
                 ctx.group,
                 task_id,
                 "completed",
                 current["updated_at"],
                 "user-1"
               )

      ended_router_reply =
        append_agent_message(ctx, task_id, ctx.router["agent_id"], "All wrapped up!")

      ended_router_reply_id = ended_router_reply["message_id"]

      assert {:ok, %{status: :ready, target_message_id: ^ended_router_reply_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      append_message(ctx, task_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router["agent_id"],
        "mentions" => %{"participant_ids" => [worker_pid]},
        "content" => [%{"type" => "text", "text" => "Worker, archive logs."}]
      })

      assert {:ok, %{status: :ready, target_message_id: nil}} =
               SuggestionTarget.resolve(ctx.group, task_id)
    end
  end

  describe "resolve/3 bounded activity gate across Task, Home, and Linear user_chat" do
    test "defers on active/tool/unavailable, allows wait_for/stopped, and ignores unrelated agent rows",
         ctx do
      linear_chat_id =
        create_user_chat(ctx, "Linear Issue", %{
          "source_refs" => %{"linear" => %{"issue_id" => "lin-1"}}
        })

      # Add 55 human users AND 20 unrelated active agent rows; none may cause false :deferred.
      for idx <- 1..55 do
        insert_participant!(ctx.group, linear_chat_id, %{
          "participant_id" => Ids.new_participant_id(),
          "actor_type" => "user",
          "user_id" => "watcher-#{idx}",
          "role_label" => "user",
          "state" => "active"
        })
      end

      for idx <- 1..20 do
        insert_participant!(ctx.group, linear_chat_id, %{
          "participant_id" => Ids.new_participant_id(),
          "actor_type" => "agent",
          "agent_id" => Ids.new_agent_id(ctx.group),
          "role_label" => "observer",
          "payload" => %{"session_id" => "ses_unrelated_#{idx}"},
          "state" => "active"
        })
      end

      router_session = "ses_linear_router"
      set_agent_session!(ctx.group, linear_chat_id, ctx.router["agent_id"], router_session)
      reply = append_agent_message(ctx, linear_chat_id, ctx.router["agent_id"], "Triaged.")
      reply_id = reply["message_id"]

      # Active Router in non-Home Linear chat -> :deferred.
      FakeSessionActivity.put(
        ctx.router["agent_id"],
        router_session,
        {:ok, %{"state" => "active", "status" => "thinking"}}
      )

      assert {:ok, %{status: :deferred, target_message_id: ^reply_id, messages: []}} =
               SuggestionTarget.resolve(ctx.group, linear_chat_id)

      # Stale message_id does NOT defer even while Router is active.
      assert {:ok, %{status: :ready, target_message_id: ^reply_id, messages: []}} =
               SuggestionTarget.resolve(ctx.group, linear_chat_id, message_id: "msg_stale")

      # Running tool call (`wait.tool_name`) is still busy -> :deferred.
      FakeSessionActivity.put(
        ctx.router["agent_id"],
        router_session,
        {:ok,
         %{
           "state" => "active",
           "status" => "running tool",
           "wait" => %{"tool_name" => "web.search", "started_at_ms" => 10}
         }}
      )

      assert {:ok, %{status: :deferred, target_message_id: ^reply_id}} =
               SuggestionTarget.resolve(ctx.group, linear_chat_id)

      # Structured `wait_for` (`waiting: true`) is idle -> :ready (20 unrelated agents ignored!).
      FakeSessionActivity.put(
        ctx.router["agent_id"],
        router_session,
        {:ok,
         %{
           "state" => "active",
           "status" => "waiting",
           "wait" => %{"reason" => "waiting for task", "started_at_ms" => 20}
         }}
      )

      assert {:ok, %{status: :ready, target_message_id: ^reply_id}} =
               SuggestionTarget.resolve(ctx.group, linear_chat_id)

      # Runtime unavailable fails closed -> :deferred.
      FakeSessionActivity.put(
        ctx.router["agent_id"],
        router_session,
        {:error, :runtime_unavailable}
      )

      assert {:ok, %{status: :deferred, target_message_id: ^reply_id}} =
               SuggestionTarget.resolve(ctx.group, linear_chat_id)

      # Stopped Router -> :ready (still unaffected by 20 unrelated agent rows).
      FakeSessionActivity.put(
        ctx.router["agent_id"],
        router_session,
        {:ok, %{"state" => "stopped"}}
      )

      assert {:ok, %{status: :ready, target_message_id: ^reply_id}} =
               SuggestionTarget.resolve(ctx.group, linear_chat_id)
    end

    test "active Task Worker defers while running and becomes ready when stopped, ignoring unrelated agents",
         ctx do
      task_id = create_task(ctx, "Busy Worker Task")

      for idx <- 1..20 do
        insert_participant!(ctx.group, task_id, %{
          "participant_id" => Ids.new_participant_id(),
          "actor_type" => "agent",
          "agent_id" => Ids.new_agent_id(ctx.group),
          "role_label" => "observer",
          "payload" => %{"session_id" => "ses_other_#{idx}"},
          "state" => "active"
        })
      end

      worker_session = "ses_task_worker"
      set_agent_session!(ctx.group, task_id, ctx.worker["agent_id"], worker_session)
      worker_reply = append_agent_message(ctx, task_id, ctx.worker["agent_id"], "Partial result.")
      worker_reply_id = worker_reply["message_id"]

      FakeSessionActivity.put(
        ctx.worker["agent_id"],
        worker_session,
        {:ok, %{"state" => "active", "status" => "working"}}
      )

      assert {:ok, %{status: :deferred, target_message_id: ^worker_reply_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)

      FakeSessionActivity.put(
        ctx.worker["agent_id"],
        worker_session,
        {:ok, %{"state" => "stopped"}}
      )

      assert {:ok, %{status: :ready, target_message_id: ^worker_reply_id}} =
               SuggestionTarget.resolve(ctx.group, task_id)
    end
  end

  # ---- helpers ----

  defp create_user_chat(ctx, title, extra \\ %{}) do
    attrs =
      Map.merge(
        %{
          "kind" => "user_chat",
          "title" => title,
          "status" => "active",
          "owner_user_id" => "user-1",
          "created_by_agent_id" => ctx.router["agent_id"],
          "participants" => [
            %{"actor_type" => "user", "user_id" => "user-1", "role_label" => "user"},
            %{
              "actor_type" => "agent",
              "agent_id" => ctx.router["agent_id"],
              "role_label" => "agent"
            }
          ]
        },
        extra
      )

    {:ok, conv} = ConversationInput.create_group_conversation(ctx.group, attrs)
    conv["conversation_id"]
  end

  defp create_task(ctx, title) do
    id = Ids.new_conversation_id()

    attrs = %{
      "title" => title,
      "owner_user_id" => "user-1",
      "content" => "Work on " <> title,
      "schedule" => %{"schedule_id" => nil, "command" => "Work on " <> title},
      "initial_message_attrs" => %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router["agent_id"],
        "client_request_id" => "delegate-task-" <> id,
        "content" => "Work on " <> title
      }
    }

    assert {:ok, _} =
             TaskConversationInput.create_with_id(
               ctx.group,
               id,
               ctx.router["agent_id"],
               ctx.worker["agent_id"],
               attrs
             )

    id
  end

  defp append_agent_message(ctx, conv_id, agent_id, text) do
    append_message(ctx, conv_id, %{
      "kind" => "message",
      "actor_type" => "agent",
      "agent_id" => agent_id,
      "content" => [%{"type" => "text", "text" => text}]
    })
  end

  defp append_message(ctx, conv_id, attrs) do
    {:ok, message} =
      ConversationServer.append_group_conversation_message(ctx.group, conv_id, attrs)

    message
  end

  defp send_system_watch_message!(ctx, conv_id, router_pid, message_type) do
    SalixIM.TestSupport.Fleet.stop_all!()
    scope = ConversationPGStore.new(ctx.group, conv_id)
    {:ok, conv, revision} = ConversationPGStore.read(scope)
    next_seq = (conv["message_tail_seq"] || conv["message_count"] || 0) + 1

    message = %{
      "seq" => next_seq,
      "message_id" => Ids.new_message_id(),
      "kind" => "message",
      "actor_type" => "system",
      "role_label" => "runtime",
      "delivery_filter" => %{"participant_ids" => [router_pid]},
      "metadata" => %{"message_type" => message_type},
      "content" => [%{"type" => "text", "text" => "Worker stopped."}],
      "created_at" => SystemsClock.system_time(:millisecond)
    }

    assert {:ok, :inserted, _, _, _} = ConversationPGStore.append(scope, revision, message)
  end

  defp task_participants(ctx, task_id) do
    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(ctx.group, task_id, limit: 50)

    user_pid = Enum.find(participants, &(&1["actor_type"] == "user"))["participant_id"]

    router_pid =
      Enum.find(participants, &(&1["agent_id"] == ctx.router["agent_id"]))["participant_id"]

    worker_pid =
      Enum.find(participants, &(&1["agent_id"] == ctx.worker["agent_id"]))["participant_id"]

    {user_pid, router_pid, worker_pid}
  end

  defp first_agent_participant_id(group_id, conv_id, agent_id) do
    {:ok, [participant | _]} =
      ConversationParticipantPGStore.active_agents_by_ids(group_id, conv_id, [agent_id], 4)

    participant["participant_id"]
  end

  defp insert_participant!(group_id, conv_id, attrs) do
    pid = attrs["participant_id"]
    scope = ConversationParticipantPGStore.new(group_id, conv_id, pid)

    pending =
      ConversationParticipantPGStore.prepare(
        scope,
        0,
        Map.put_new(attrs, "created_at", SystemsClock.system_time(:millisecond)),
        :inserted
      )

    {:ok, :inserted, record} = ConversationParticipantPGStore.execute(pending)
    record
  end

  defp set_participant_state!(group_id, conv_id, pid, state) do
    scope = ConversationParticipantPGStore.new(group_id, conv_id, pid)
    {:ok, current, rev} = ConversationParticipantPGStore.read(scope)
    updated = Map.put(current, "state", state)
    pending = ConversationParticipantPGStore.prepare(scope, rev, updated, :updated)
    {:ok, _record} = ConversationParticipantPGStore.execute(pending)
  end

  defp set_agent_session!(group_id, conv_id, agent_id, session_id) do
    {:ok, [participant | _]} =
      ConversationParticipantPGStore.active_agents_by_ids(group_id, conv_id, [agent_id], 4)

    pid = participant["participant_id"]
    scope = ConversationParticipantPGStore.new(group_id, conv_id, pid)
    {:ok, current, rev} = ConversationParticipantPGStore.read(scope)
    payload = Map.put(current["payload"] || %{}, "session_id", session_id)
    updated = Map.put(current, "payload", payload)
    pending = ConversationParticipantPGStore.prepare(scope, rev, updated, :updated)
    {:ok, _record} = ConversationParticipantPGStore.execute(pending)
  end
end
