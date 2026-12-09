defmodule SalixIM.TriageRouterHandoffBoundaryTest do
  @moduledoc """
  Durable regression coverage for the existing boundaries a Triage handoff can
  reuse. These are two separate runtime checks, not a model-driven handoff E2E:
  Router admission is Session-local, while canonical Task reservation is not.
  No Worker runs and no Slack participant is created.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.AgentActor
  alias SalixAgent.TestSupport.SessionData
  alias SalixIM.{ConversationServer, Conversations, TaskConversationInput}
  alias SalixIM.Triage.{DelegationAuthorization, ReadModel}
  alias SalixStore.{Crypto, Repo, RuntimeIds, TriageKeys}

  defmodule TargetAuthority do
    def authorize_target(original, router, worker) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:authorized_target, original.obligation_id, router, worker}
      )

      Process.get(:triage_target_authority, :ok)
    end
  end

  defmodule SourceFreshness do
    def check(original, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:checked_source, original.obligation_id}
      )

      Process.get(:triage_source_freshness, {:ok, %{status: :fresh}})
    end
  end

  defmodule MirroredSource do
    def get_slack_triage_authority(_tenant, _group, _connect, _channel),
      do: {:ok, Process.get(:mirrored_authority)}

    def lookup_claim(_scope), do: {:ok, :triage, String.duplicate("c", 64)}

    def read_thread(_scope, _root, _opts),
      do: {:ok, %{messages: Process.get(:mirrored_messages), reactions: [], complete?: true}}
  end

  defmodule NoModel do
    def complete(_, _, _), do: raise("boundary test must not call a model")
    def complete_stream(_, _, _, _), do: raise("boundary test must not stream a model")
  end

  defmodule NoWakeDelivery do
    # This fixture exercises Task settlement without admitting or running Worker input.
    def notify_conversation(_, _), do: :ok

    def get_session(agent_id, session_id, opts),
      do: SalixAgent.Runtime.get_session(agent_id, session_id, opts)

    def get_session_messages(agent_id, session_id),
      do: SalixAgent.Runtime.get_session_messages(agent_id, session_id)
  end

  setup do
    SalixIM.TestSupport.Fleet.stop_all!()
    SalixAgent.TestSupport.stop_all_agents()

    overrides = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_agent, :llm, NoModel},
      {:salix_im, :agent_delivery_mod, NoWakeDelivery},
      {:salix_im, :conversation_placement, SalixIM.ConversationPlacement.LocalFleet}
    ]

    previous =
      Enum.map(overrides, fn {app, key, value} ->
        old = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end)

    on_exit(fn ->
      try do
        SalixIM.TestSupport.Fleet.stop_all!()
        SalixAgent.TestSupport.stop_all_agents()
      after
        for {app, key, old} <- previous do
          case old do
            {:ok, value} -> SystemsRuntime.put_env(app, key, value)
            :error -> SystemsRuntime.delete_env(app, key)
          end
        end
      end
    end)

    start_supervised!(SalixStore.S3.Fake)

    agent_id = SalixAgent.TestSupport.new_agent_id()

    router =
      SalixAgent.TestSupport.create_control_agent!(agent_id, %{
        "role" => "router",
        "runtime_config" => %{"kind" => "internal"}
      })

    SalixAgent.TestSupport.create_control_group!(router["group_id"], %{
      "router_agent_id" => agent_id
    })

    {:ok, session_id} = RuntimeIds.persisted_router_session_id(router)
    {:ok, _} = SalixAgent.TestSupport.SessionFixture.create(agent_id, session_id)
    %{router: router, session_id: session_id}
  end

  test "Router admission dedupes retries and actor restarts, but not explicit Session rotation",
       %{
         router: router,
         session_id: session_id
       } do
    agent_id = router["agent_id"]
    source = "triage-delegation:immutable-obligation:0"
    payload = %{content: "Investigate the same synthetic source read-only.", role: "user"}
    opts = [source_message_id: source, kind: "im_provider", no_wake: true, create: true]

    assert {:ok, :created} = SalixAgent.deliver(agent_id, payload, opts)

    # The caller loses the successful reply and repeats the exact same input.
    assert {:ok, :duplicate} = SalixAgent.deliver(agent_id, payload, opts)
    SalixAgent.TestSupport.stop_all_agents()
    assert {:ok, :duplicate} = SalixAgent.deliver(agent_id, payload, opts)
    assert source_count(agent_id, [session_id], source) == 1

    assert {:ok, rotated} =
             AgentActor.switch_router_session(agent_id, router["tenant_id"], session_id)

    new_session_id = rotated["router_session_id"]
    assert source_count(agent_id, [new_session_id], source) == 0
    assert {:ok, :created} = SalixAgent.deliver(agent_id, payload, opts)
    assert source_count(agent_id, [session_id, new_session_id], source) == 2
    assert {:ok, :duplicate} = SalixAgent.deliver(agent_id, payload, opts)
    assert tasks(router["group_id"]) == []
  end

  test "a stable Task request retains one Task, command and source trace across retries and rotation",
       %{
         router: router,
         session_id: session_id
       } do
    agent_id = router["agent_id"]
    group_id = router["group_id"]

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(router["tenant_id"], group_id, %{
        "role" => "worker"
      })

    attrs = %{
      "client_request_id" => "triage-delegation:immutable-task-obligation:0",
      "title" => "Inspect synthetic source",
      "content" => "Read-only inspection of synthetic source",
      "source_refs" => %{"triage_obligation_id" => "immutable-task-obligation"},
      "conversation_metadata" => %{"source" => "bft_triage"}
    }

    reserve = fn input ->
      ConversationServer.reserve_task_conversation_id(
        group_id,
        agent_id,
        worker["agent_id"],
        input
      )
    end

    assert {:ok, conversation_id} = reserve.(attrs)

    assert {:ok, %{"disposition" => "reserved_task_unavailable"}} =
             ConversationServer.lookup_task_create_request(group_id, attrs["client_request_id"])

    materialize = fn ->
      assert {:ok, ^conversation_id} = reserve.(attrs)

      TaskConversationInput.create_with_id(
        group_id,
        conversation_id,
        agent_id,
        worker["agent_id"],
        attrs
        |> Map.put("schedule", %{"schedule_id" => nil, "command" => attrs["content"]})
        |> Map.put("initial_message_attrs", %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => agent_id,
          "content" => attrs["content"],
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-task-" <> conversation_id
        })
      )
    end

    assert {:ok, %{"conversation_id" => ^conversation_id}} = materialize.()
    assert_single_task_trace!(group_id, conversation_id, attrs)

    assert {:ok, %{"disposition" => "created", "conversation_id" => ^conversation_id}} =
             ConversationServer.lookup_task_create_request(group_id, attrs["client_request_id"])

    assert {:ok, %{"disposition" => "not_created"}} =
             ConversationServer.lookup_task_create_request(group_id, "unreserved-identity")

    # Discard success, retry, then stop both kinds of owner before retrying.
    assert {:ok, %{"conversation_id" => ^conversation_id}} = materialize.()
    SalixIM.TestSupport.Fleet.stop_all!()
    SalixAgent.TestSupport.stop_all_agents()
    assert {:ok, %{"conversation_id" => ^conversation_id}} = materialize.()
    assert_single_task_trace!(group_id, conversation_id, attrs)

    assert {:ok, _rotated} =
             AgentActor.switch_router_session(agent_id, router["tenant_id"], session_id)

    assert {:ok, %{"conversation_id" => ^conversation_id}} = materialize.()
    assert_single_task_trace!(group_id, conversation_id, attrs)

    assert {:error, {:conflict, _}} = reserve.(Map.put(attrs, "content", "Different command"))
    assert_single_task_trace!(group_id, conversation_id, attrs)
  end

  test "Task authorization selects the immutable obligation and fails closed on stale or foreign scope",
       %{router: router} do
    {namespace, obligation, project_id} = seed_original!(router)
    ref = "triage-delegation:#{obligation}:0"
    scope = %{group_id: router["group_id"], agent_id: router["agent_id"]}
    params = %{"triage_delegation_ref" => ref, "agent_id" => "chosen-worker"}

    origin = %{
      "provider" => "slack",
      "source_actor_type" => "provider_system",
      "source_message_id" => ref,
      "agent_group_id" => scope.group_id,
      "triage_delegation" => %{
        "schema" => "comma.triage-delegation-origin.v1",
        "namespace_key" => TriageKeys.namespace_key(namespace),
        "obligation_id" => obligation,
        "index" => 0,
        "request_id" => ref,
        "router_agent_id" => scope.agent_id,
        "group_id" => scope.group_id
      }
    }

    context = %{
      trusted_origins: [origin],
      source_message_ids: [ref],
      acting: {:person, origin, nil}
    }

    opts = [authority_port: TargetAuthority, freshness_port: SourceFreshness]

    assert {:ok, authorized} = DelegationAuthorization.prepare(scope, context, params, opts)
    assert authorized.request_id == ref
    assert authorized.source_refs["triage_obligation_id"] == obligation
    refute Map.has_key?(authorized.source_refs, "origin_session_id")
    assert_receive {:authorized_target, ^obligation, _, "chosen-worker"}
    assert_receive {:checked_source, ^obligation}

    # The same original source remains addressable after the product effect
    # settled. A lookup is read-only and must not reserve the absent Task.
    assert {:ok, %{"disposition" => "not_created"}} =
             ReadModel.delegation_task(
               namespace,
               project_id,
               scope.group_id,
               "product-router",
               obligation,
               0
             )

    assert tasks(scope.group_id) == []

    for {project, group, agent, index} <- [
          {"foreign", scope.group_id, "product-router", 0},
          {project_id, scope.group_id, "foreign", 0},
          {project_id, "foreign", "product-router", 0},
          {project_id, scope.group_id, "product-router", 1}
        ] do
      assert {:error, :not_found} =
               ReadModel.delegation_task(namespace, project, group, agent, obligation, index)
    end

    for {bad_context, bad_params} <- [
          {context, Map.delete(params, "triage_delegation_ref")},
          {context, Map.put(params, "triage_delegation_ref", "made-up")},
          {context, Map.put(params, "schedule", %{})},
          {Map.put(context, :source_message_ids, []), params},
          {Map.put(context, :acting, {:person, %{}, nil}), params},
          {update_in(context, [:acting], fn {kind, origin, source} ->
             {kind, put_in(origin, ["triage_delegation", "group_id"], "foreign"), source}
           end), params},
          {update_in(context, [:acting], fn {kind, origin, source} ->
             {kind, put_in(origin, ["triage_delegation", "index"], 1), source}
           end), params}
        ] do
      assert {:error, _} = DelegationAuthorization.prepare(scope, bad_context, bad_params, opts)
      refute_receive {:authorized_target, _, _, _}, 0
      refute_receive {:checked_source, _}, 0
    end

    Process.put(:triage_target_authority, {:error, :delegation_authority_changed, false})

    assert {:error, "triage_delegation_authority_rejected: delegation_authority_changed"} =
             DelegationAuthorization.prepare(scope, context, params, opts)

    assert_receive {:authorized_target, _, _, _}
    refute_receive {:checked_source, _}, 0

    Process.put(:triage_target_authority, :ok)
    Process.put(:triage_source_freshness, {:ok, %{status: :stale, reason: :new_source_message}})

    assert {:error, "triage_delegation_source_stale: new_source_message"} =
             DelegationAuthorization.prepare(scope, context, params, opts)

    assert tasks(scope.group_id) == []
    assert {:ok, nil} = DelegationAuthorization.prepare(scope, %{}, %{}, opts)
  end

  test "product investigation protects the public sink and retains stale settlement across restart",
       %{router: router} do
    previous = SystemsRuntime.fetch_env(:salix_im, :triage_delegation_mod)
    SystemsRuntime.put_env(:salix_im, :triage_delegation_mod, TargetAuthority)

    on_exit(fn ->
      case previous do
        {:ok, value} -> SystemsRuntime.put_env(:salix_im, :triage_delegation_mod, value)
        :error -> SystemsRuntime.delete_env(:salix_im, :triage_delegation_mod)
      end
    end)

    group = router["group_id"]

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(router["tenant_id"], group, %{
        "role" => "worker"
      })

    worker_id = worker["agent_id"]

    {namespace, obligation, _} =
      seed_original!(router, %{
        "target" => %{
          "connect_id" => "fixture-no-network",
          "channel_id" => "C-SYNTHETIC",
          "thread_ts" => "1789113600.000001"
        },
        "delegations" => [
          %{
            "task" => "Inspect source",
            "source_refs" => ["source-A"],
            "worker_ref" => "comma-agent://" <> worker_id
          }
        ]
      })

    grant = %{
      "namespace_key" => TriageKeys.namespace_key(namespace),
      "obligation_id" => obligation,
      "index" => 0,
      "worker_agent_id" => worker_id
    }

    attrs = %{
      "client_request_id" => "triage-delegation:#{obligation}:0",
      "title" => "Inspect source",
      "content" => "Inspect source",
      "source_refs" => %{"triage_investigation" => grant}
    }

    assert {:ok, conversation_id} =
             ConversationServer.reserve_task_conversation_id(
               group,
               router["agent_id"],
               worker_id,
               attrs
             )

    assert {:ok, _} =
             TaskConversationInput.create_with_id(
               group,
               conversation_id,
               router["agent_id"],
               worker_id,
               attrs
               |> Map.put("schedule", %{"schedule_id" => nil, "command" => attrs["content"]})
               |> Map.put("initial_message_attrs", %{
                 "actor_type" => "agent",
                 "agent_id" => router["agent_id"],
                 "content" => attrs["content"],
                 "client_request_id" => "delegate-task-" <> conversation_id
               })
             )

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group, conversation_id)

    delegator = Enum.find(participants, &(&1["role_label"] == "delegator"))
    sink = Enum.find(participants, &(&1["role_label"] == "triage_result"))
    assert delegator["notification_filter"] == %{"messages" => "none", "statuses" => "none"}
    assert sink["notification_filter"] == %{"messages" => "mentioned", "statuses" => "none"}

    assert {:ok, progress} =
             ConversationServer.append_group_conversation_agent_message(
               group,
               conversation_id,
               worker_id,
               %{"content" => "Private evidence", "client_request_id" => "private-evidence"}
             )

    assert {:ok, private} =
             Conversations.get_group_conversation_message(
               group,
               conversation_id,
               progress["message_id"]
             )

    refute SalixIM.ConversationMessage.targets_participant?(sink, private)
    refute SalixIM.ConversationMessage.targets_participant?(delegator, private)

    assert {:error, {:bad_request, _}} =
             ConversationServer.append_group_conversation_agent_message(
               group,
               conversation_id,
               worker_id,
               %{
                 "content" => "Attempt to bypass completion",
                 "mentions" => %{"participant_ids" => [sink["participant_id"]]},
                 "delivery_filter" => %{"participant_ids" => [sink["participant_id"]]}
               }
             )

    assert {:error, {:bad_request, _}} =
             ConversationServer.append_group_conversation_agent_message(
               group,
               conversation_id,
               worker_id,
               %{
                 "content" => "Fake completion",
                 "metadata" => %{"triage_investigation_result" => %{}}
               }
             )

    snapshot = %{
      "target" => %{},
      "product_identity" => %{"project_salix_group_id" => group},
      "communication" => %{}
    }

    assert {:ok, source} =
             ConversationServer.record_triage_source(group, conversation_id, worker_id, snapshot)

    decision = %{
      "kind" => "silence",
      "reason" => "No useful public addition",
      "source_refs" => []
    }

    assert {:ok, result} =
             ConversationServer.complete_triage_investigation(
               group,
               conversation_id,
               worker_id,
               source["message_id"],
               decision
             )

    assert {:ok, public} =
             Conversations.get_group_conversation_message(
               group,
               conversation_id,
               result["message_id"]
             )

    assert SalixIM.ConversationMessage.targets_participant?(sink, public)
    refute SalixIM.ConversationMessage.targets_participant?(delegator, public)
    # This fixture has no live source authority. Let the real sink settle it
    # before checking recovery; a manual applied result would race that sink.
    settled_task =
      SalixAgent.LiveLlmTestSupport.eventually(
        fn ->
          {:ok, task} = Conversations.get_group_conversation(group, conversation_id)

          if get_in(task, ["metadata", "triage_investigation_state", "state"]) == "retry",
            do: {:ok, task},
            else: :retry
        end,
        10_000
      )

    assert settled_task["status"] == "active"
    settled_lifecycle = get_in(settled_task, ["metadata", "triage_investigation_state"])
    assert settled_lifecycle["state"] == "retry"
    assert settled_lifecycle["current_source"] == source["message_id"]
    assert settled_lifecycle["settled_sources"] == [source["message_id"]]

    SalixIM.TestSupport.Fleet.stop_all!()

    assert {:error, :triage_source_changed_read_again} =
             ConversationServer.complete_triage_investigation(
               group,
               conversation_id,
               worker_id,
               source["message_id"],
               decision
             )

    assert {:ok, task} = Conversations.get_group_conversation(group, conversation_id)
    assert task["status"] == "active"
    lifecycle = get_in(task, ["metadata", "triage_investigation_state"])
    assert lifecycle == settled_lifecycle
  end

  defmodule CmftAckDispatcher do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
  end

  defmodule FreshSlackMirrorReader do
    def read_thread(_scope, root_ts, _opts) do
      {:ok,
       %{
         messages: [
           %{
             "message_ts" => root_ts,
             "message_ts_us" => 1_789_113_600_000_001,
             "thread_ts" => "",
             "version" => 1,
             "actor_id" => "U_USER",
             "text" => "Need investigation",
             "deleted" => false
           }
         ],
         reactions: [],
         complete?: true
       }}
    end
  end

  test "mixed CMFT turn persists real Tasks through SalixIM.Provider while blocking settled replays and cloud passive bypasses",
       %{router: router, session_id: session_id} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    group = router["group_id"]
    router_id = router["agent_id"]

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(router["tenant_id"], group, %{
        "role" => "worker"
      })

    overrides = [
      {:salix_agent, :cmft_inbound_dispatcher, CmftAckDispatcher},
      {:salix_agent, :im_provider_mod, SalixIM.Provider},
      {:salix_im, :triage_delegation_mod, TargetAuthority},
      {:salix_im, :slack_triage_clickhouse_reader_mod, FreshSlackMirrorReader}
    ]

    previous =
      Enum.map(overrides, fn {app, key, value} ->
        old = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end)

    on_exit(fn ->
      for {app, key, old} <- previous do
        case old do
          {:ok, value} -> SystemsRuntime.put_env(app, key, value)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    connect_id = SalixStore.Ids.new_connect_id()
    connect_gen = SalixStore.ULID.generate()
    root_ts = "1789113600.000001"

    connect = %{
      "tenant_id" => router["tenant_id"],
      "group_id" => group,
      "provider" => "slack",
      "connect_id" => connect_id,
      "connect_generation" => connect_gen,
      "workspace_id" => "T_MIXED",
      "approved_channel_id" => "C_MIXED",
      "inbound_agent_id" => router_id,
      "bot_token" => "xoxb-synthetic-never-used",
      "bot_user_id" => "U_BOT",
      "bot_id" => "B_BOT",
      "app_id" => "A_BOT",
      "oauth_completed_at" => 1,
      "triage_enabled" => true,
      "triage_provisioned_at" => 1
    }

    {:ok, _} =
      SalixStore.CasRecord.create(SalixStore.Keys.ctl_im_connect(group, connect_id), connect)

    {:ok, _} =
      SalixStore.SlackTriageChannels.provision(%{
        "tenant_id" => router["tenant_id"],
        "group_id" => group,
        "connect_id" => connect_id,
        "installation_generation" => connect_gen,
        "workspace_id" => "T_MIXED",
        "channel_id" => "C_MIXED",
        "channel_name" => "mixed"
      })

    {:ok, live_authority} =
      SalixIM.ProviderConnects.get_slack_triage_authority(
        router["tenant_id"],
        group,
        connect_id,
        "C_MIXED"
      )

    route_scope = %{
      "tenant_id" => router["tenant_id"],
      "group_id" => group,
      "connect_id" => connect_id,
      "connect_generation" => live_authority["connect_generation"],
      "workspace_id" => "T_MIXED",
      "channel_id" => "C_MIXED",
      "root_thread_ts" => root_ts
    }

    assert {:ok, :triage} =
             SalixIM.Provider.Slack.ThreadRouteOwner.claim_triage(
               route_scope,
               String.duplicate("c", 64)
             )

    seed_triage_turn = fn task_text ->
      {namespace, obligation, _project_id} =
        seed_original!(router, %{
          "target" => %{
            "connect_id" => connect_id,
            "connect_generation" => live_authority["connect_generation"],
            "workspace_id" => "T_MIXED",
            "channel_id" => "C_MIXED",
            "thread_ts" => root_ts
          },
          "target_cutoff" => %{"event_message_timestamps" => [root_ts]},
          "source_messages" => [
            %{
              "message_ts" => root_ts,
              "message_ts_us" => 1_789_113_600_000_001,
              "observed_version" => 1
            }
          ],
          "delegations" => [
            %{
              "task" => task_text,
              "source_refs" => ["source-A"],
              "worker_ref" => "comma-agent://" <> worker["agent_id"]
            }
          ]
        })

      ref = "triage-delegation:#{obligation}:0"

      origin = %{
        "provider" => "slack",
        "source_actor_type" => "provider_system",
        "source_message_id" => ref,
        "agent_group_id" => group,
        "triage_delegation" => %{
          "schema" => "comma.triage-delegation-origin.v1",
          "namespace_key" => TriageKeys.namespace_key(namespace),
          "obligation_id" => obligation,
          "index" => 0,
          "request_id" => ref,
          "router_agent_id" => router_id,
          "group_id" => group
        }
      }

      {obligation, ref, origin}
    end

    stage_cmft = fn source_id, origin ->
      assert {:ok, :committed, []} =
               SalixAgent.AgentActor.SessionDelivery.stage(
                 router_id,
                 %{
                   source_message_id: source_id,
                   payload: %{
                     session_id: session_id,
                     kind: "user",
                     role: "user",
                     content: "input " <> source_id,
                     trusted_origin: origin
                   }
                 },
                 cmft_check: true
               )
    end

    {obligation_1, triage_ref_1, triage_origin_1} = seed_triage_turn.("Inspect Turn 1")
    schedule_id = "schedule:sch_brief:1700000000"
    human_id = "slack:C_MIXED:1789113605.000001"

    human_origin = %{
      "provider" => "slack",
      "source_actor_type" => "provider_user",
      "source_message_id" => human_id,
      "agent_group_id" => group,
      "provider_context" => %{
        "connect_id" => connect_id,
        "channel_id" => "C_MIXED",
        "thread_ts" => "1789113605.000001"
      }
    }

    stage_cmft.(schedule_id, nil)
    stage_cmft.(triage_ref_1, triage_origin_1)
    stage_cmft.(human_id, human_origin)

    mixed_opts = [
      role: "router",
      source_message_ids: [schedule_id, triage_ref_1, human_id],
      requester_source_message_ids: [human_id],
      origins: %{human_id => human_origin}
    ]

    # 1. Valid mixed turn: triage_delegation_ref creates a real canonical Triage Task.
    assert {:ok, %{error: false, content: triage_json}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "Inspect Turn 1",
                 "content" => "Inspect Turn 1 source",
                 "triage_delegation_ref" => triage_ref_1
               },
               mixed_opts
             )

    triage_task_id = Jason.decode!(triage_json)["conversation_id"]
    assert {:ok, triage_task} = Conversations.get_group_conversation(group, triage_task_id)
    assert triage_task["source_refs"]["triage_obligation_id"] == obligation_1

    # 2. Valid mixed turn: explicit own_work creates a real ordinary Task without Triage refs.
    assert {:ok, %{error: false, content: own_work_json}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "PR merge brief",
                 "content" => "Run PR merge brief",
                 "own_work" => true
               },
               mixed_opts
             )

    own_work_task_id = Jason.decode!(own_work_json)["conversation_id"]
    assert {:ok, own_work_task} = Conversations.get_group_conversation(group, own_work_task_id)
    assert own_work_task["source_refs"]["triage_obligation_id"] == nil
    assert own_work_task["source_refs"]["task_reply_source"] == nil

    # 3. Valid mixed turn: signed human source creates a real human Task without hitting Triage auth.
    assert {:ok, %{error: false, content: human_json}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "Human request",
                 "content" => "Handle human question",
                 "source_message_id" => human_id
               },
               mixed_opts
             )

    human_task_id = Jason.decode!(human_json)["conversation_id"]
    assert {:ok, human_task} = Conversations.get_group_conversation(group, human_task_id)
    assert human_task["source_refs"]["triage_obligation_id"] == nil
    assert length(tasks(group)) == 3

    # 4. Idempotency and negative boundaries: repeating the same Triage ref
    # returns the same Task, while forged/non-Session refs, forged schedules,
    # truncated batches, and unsigned human selections persist no new Task.
    assert {:ok, %{error: false, content: triage_repeat_json}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "Inspect Turn 1",
                 "content" => "Inspect Turn 1 source",
                 "triage_delegation_ref" => triage_ref_1
               },
               mixed_opts
             )

    assert Jason.decode!(triage_repeat_json)["conversation_id"] == triage_task_id

    {_obligation_2, triage_ref_2, triage_origin_2} = seed_triage_turn.("Unstaged Turn 2")

    # Unstaged Triage ref (not delivered to this Session) is rejected.
    assert {:ok, %{error: true, error_class: "triage_delegation_ref_unknown"}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "Unstaged ref",
                 "content" => "Unstaged ref",
                 "triage_delegation_ref" => triage_ref_2
               },
               role: "router",
               source_message_ids: [triage_ref_2, human_id],
               requester_source_message_ids: [human_id],
               origins: %{human_id => human_origin}
             )

    # Pure Triage + forged non-Session schedule cannot unlock own_work.
    stage_cmft.(triage_ref_2, triage_origin_2)

    assert {:ok, %{error: true, error_class: "triage_delegation_ref_required"}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "Forged schedule own_work",
                 "content" => "Forged schedule own_work",
                 "own_work" => true
               },
               role: "router",
               source_message_ids: ["schedule:never_delivered:1", triage_ref_2],
               requester_source_message_ids: [triage_ref_2],
               origins: %{triage_ref_2 => triage_origin_2}
             )

    # Truncated mixed batch fails closed on own_work.
    assert {:ok, %{error: true, error_class: "triage_delegation_ref_required"}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "Truncated own_work",
                 "content" => "Truncated own_work",
                 "own_work" => true
               },
               Keyword.put(mixed_opts, :source_message_ids_truncated, true)
             )

    # Unsigned human source cannot bypass token signing.
    assert {:ok, %{error: true, error_class: "task_source_invalid"}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "agent_id" => worker["agent_id"],
                 "runs_on" => %{"kind" => "default"},
                 "title" => "Unsigned human",
                 "content" => "Unsigned human",
                 "source_message_id" => human_id
               },
               role: "router",
               source_message_ids: [human_id, triage_ref_2],
               requester_source_message_ids: [triage_ref_2],
               origins: %{triage_ref_2 => triage_origin_2}
             )

    # 5. Cloud passive context riding beside Triage cannot unlock own_work or persist a Task.
    cloud_ctx =
      %{
        agent_id: router_id,
        session_id: session_id,
        tenant_id: router["tenant_id"],
        group_id: group,
        role: "router",
        runtime_kind: :internal,
        llm_tool_envelope: true,
        source_message_ids: [triage_ref_2, "meeting-passive-1"],
        context_only_source_message_ids: ["meeting-passive-1"],
        passive_source_message_ids: ["meeting-passive-1"],
        trusted_origins: [
          triage_origin_2,
          %{
            "provider" => "feishu",
            "source_actor_type" => "provider_system",
            "source_message_id" => "meeting-passive-1",
            "agent_group_id" => group
          }
        ]
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    cloud_ctx =
      Map.put(
        cloud_ctx,
        :tool_disclosure,
        SalixAgent.ToolDisclosure.materialize("router", :internal, cloud_ctx)
      )

    assert [%{error: true, error_class: "triage_delegation_ref_required"}] =
             SalixAgent.Tools.execute(
               [
                 %{
                   id: "cloud-passive-own-work",
                   name: "call",
                   args: %{
                     "tool" => "im_api.internal.task.create",
                     "params" => %{
                       "connect_id" => "internal",
                       "agent_id" => worker["agent_id"],
                       "runs_on" => %{"kind" => "default"},
                       "title" => "Passive bypass",
                       "content" => "Passive bypass",
                       "own_work" => true
                     }
                   }
                 }
               ],
               cloud_ctx
             )

    assert length(tasks(group)) == 3
  end

  test "mixed activation with two waiting people and a scheduled brief creates unattributed own_work Tasks on both internal and CMFT Routers",
       %{router: router, session_id: session_id} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    group = router["group_id"]
    router_id = router["agent_id"]

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(router["tenant_id"], group, %{
        "role" => "worker"
      })

    overrides = [
      {:salix_agent, :cmft_inbound_dispatcher, CmftAckDispatcher},
      {:salix_agent, :im_provider_mod, SalixIM.Provider}
    ]

    previous =
      Enum.map(overrides, fn {app, key, value} ->
        old = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end)

    on_exit(fn ->
      for {app, key, old} <- previous do
        case old do
          {:ok, value} -> SystemsRuntime.put_env(app, key, value)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    person_a_id = "im_provider:slack:connect-1:EvPersonA"
    person_b_id = "im_provider:slack:connect-1:EvPersonB"
    schedule_id = "schedule:sch_pr_brief:1700000100"

    origin_a = %{
      "provider" => "internal",
      "conversation_kind" => "direct",
      "conversation_id" => "cnv_person_a",
      "source_actor_type" => "user",
      "participant_id" => "person-a",
      "source_message_id" => person_a_id,
      "agent_group_id" => group
    }

    origin_b = %{
      "provider" => "internal",
      "conversation_kind" => "direct",
      "conversation_id" => "cnv_person_b",
      "source_actor_type" => "user",
      "participant_id" => "person-b",
      "source_message_id" => person_b_id,
      "agent_group_id" => group
    }

    schedule_origin = %{
      "provider" => "schedule",
      "source_actor_type" => "system",
      "source_message_id" => schedule_id,
      "agent_group_id" => group
    }

    assert SalixAgent.Principal.from_origin(origin_a) == {:comma_user, "person-a"}
    assert SalixAgent.Principal.from_origin(origin_b) == {:comma_user, "person-b"}

    for {id, origin} <- [
          {person_a_id, origin_a},
          {person_b_id, origin_b},
          {schedule_id, schedule_origin}
        ] do
      assert {:ok, :committed, []} =
               SalixAgent.AgentActor.SessionDelivery.stage(
                 router_id,
                 %{
                   source_message_id: id,
                   payload: %{
                     session_id: session_id,
                     kind: "user",
                     role: "user",
                     content: "input " <> id,
                     trusted_origin: origin
                   }
                 },
                 cmft_check: true
               )
    end

    # 1. Salix internal Router path: bare task.create is refused with own_work guidance,
    #    and retrying with own_work: true persists a Task carrying neither person A nor B.
    cloud_ctx =
      %{
        agent_id: router_id,
        session_id: session_id,
        tenant_id: router["tenant_id"],
        group_id: group,
        role: "router",
        runtime_kind: :internal,
        llm_tool_envelope: true,
        source_message_ids: [person_a_id, person_b_id, schedule_id],
        trusted_origins: [origin_a, origin_b, schedule_origin]
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    cloud_ctx =
      Map.put(
        cloud_ctx,
        :tool_disclosure,
        SalixAgent.ToolDisclosure.materialize("router", :internal, cloud_ctx)
      )

    bare_params = %{
      "connect_id" => "internal",
      "agent_id" => worker["agent_id"],
      "runs_on" => %{"kind" => "default"},
      "title" => "Scheduled PR brief (internal)",
      "content" => "Generate scheduled PR merge brief"
    }

    assert [%{error: true, error_class: "acting_source_required", content: cloud_err}] =
             SalixAgent.Tools.execute(
               [
                 %{
                   id: "cloud-bare-brief",
                   name: "call",
                   args: %{
                     "tool" => "im_api.internal.task.create",
                     "params" => bare_params
                   }
                 }
               ],
               cloud_ctx
             )

    assert cloud_err =~ "own_work: true"
    assert cloud_err =~ person_a_id
    assert cloud_err =~ person_b_id
    refute cloud_err =~ "outside script.run"

    # Nested inside an unnamed script.run, guidance directs the Router back to the top level
    # (nested calls preserve the outer :unnamed binding), where the own_work retry below succeeds.
    assert {:ok, script_ctx} =
             SalixAgent.ToolCallProvenance.bind_person(
               %{name: "script.run", args: %{}},
               cloud_ctx
             )

    script_ctx =
      script_ctx
      |> Map.delete(:llm_tool_envelope)
      |> Map.put(:runtime_kind, :script)

    assert [%{error: true, error_class: "acting_source_required", content: script_err}] =
             SalixAgent.Tools.execute(
               [
                 %{
                   id: "script-bare-brief",
                   name: "im_api.internal.task.create",
                   args: bare_params
                 }
               ],
               script_ctx
             )

    assert script_err =~ "outside script.run"
    assert script_err =~ "own_work: true"

    assert [%{error: false, content: cloud_ok_json}] =
             SalixAgent.Tools.execute(
               [
                 %{
                   id: "cloud-own-work-brief",
                   name: "call",
                   args: %{
                     "tool" => "im_api.internal.task.create",
                     "params" => Map.put(bare_params, "own_work", true)
                   }
                 }
               ],
               cloud_ctx
             )

    cloud_task_id = Jason.decode!(cloud_ok_json)["conversation_id"]
    assert {:ok, cloud_task} = Conversations.get_group_conversation(group, cloud_task_id)
    assert cloud_task["source_refs"]["ifc_requester"] == nil
    assert cloud_task["source_refs"]["origin_chat"] == nil
    assert cloud_task["source_refs"]["task_reply_source"] == nil

    # 2. CMFT Router path (latest dispatch token signed for person B): bare task.create is
    #    refused with own_work guidance, and retrying with own_work: true persists a Task
    #    carrying neither person A nor person B.
    cmft_opts = [
      role: "router",
      source_message_ids: [person_a_id, schedule_id, person_b_id],
      requester_source_message_ids: [person_b_id],
      origins: %{person_b_id => origin_b}
    ]

    cmft_bare_params = %{
      "connect_id" => "internal",
      "agent_id" => worker["agent_id"],
      "runs_on" => %{"kind" => "default"},
      "title" => "Scheduled PR brief (CMFT)",
      "content" => "Generate scheduled PR merge brief"
    }

    assert {:ok, %{error: true, error_class: "acting_source_required", content: cmft_err}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               cmft_bare_params,
               cmft_opts
             )

    assert cmft_err =~ "own_work: true"
    assert cmft_err =~ person_a_id
    assert cmft_err =~ person_b_id

    assert {:ok, %{error: false, content: cmft_ok_json}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               Map.put(cmft_bare_params, "own_work", true),
               cmft_opts
             )

    cmft_task_id = Jason.decode!(cmft_ok_json)["conversation_id"]
    assert {:ok, cmft_task} = Conversations.get_group_conversation(group, cmft_task_id)
    assert cmft_task["source_refs"]["ifc_requester"] == nil
    assert cmft_task["source_refs"]["origin_chat"] == nil
    assert cmft_task["source_refs"]["task_reply_source"] == nil

    # Control: an explicit human Task for person B in the same CMFT turn keeps person B's
    # requester provenance, proving the fixture would expose requester leakage on own_work.
    assert {:ok, %{error: false, content: person_b_json}} =
             SalixAgent.ExternalToolCall.execute(
               router_id,
               session_id,
               "im_api.internal.task.create",
               Map.merge(cmft_bare_params, %{
                 "title" => "Person B explicit task",
                 "source_message_id" => person_b_id
               }),
               cmft_opts
             )

    person_b_task_id = Jason.decode!(person_b_json)["conversation_id"]
    assert {:ok, person_b_task} = Conversations.get_group_conversation(group, person_b_task_id)
    assert person_b_task["source_refs"]["ifc_requester"] == "comma_user|person-b"
  end

  defp seed_original!(router, payload_overrides \\ %{}) do
    run_id = "handoff-read-" <> SalixStore.ULID.generate()
    namespace = "handoff-boundary"
    namespace_key = TriageKeys.namespace_key(namespace)
    obligation = "triage-product-" <> Crypto.hex(run_id)
    project_id = "project-" <> run_id

    Repo.query!(
      "INSERT INTO triage_runs (record_key, namespace_key, run_id, body) VALUES ($1,$2,$3,$4)",
      [
        "handoff-run://#{run_id}",
        namespace_key,
        run_id,
        %{
          "schema" => "comma.triage-run.v1",
          "run_id" => run_id,
          "authoritative" => true,
          "created_at" => 1,
          "status" => "evaluated"
        }
      ]
    )

    Repo.query!(
      """
      INSERT INTO triage_product_obligations (namespace_key, run_id, obligation_id, payload, state)
      VALUES ($1,$2,$3,$4,'applied')
      """,
      [
        namespace_key,
        run_id,
        obligation,
        Map.merge(
          %{
            "schema" => "comma.triage-product-obligation.v1",
            "obligation_id" => obligation,
            "namespace" => namespace,
            "fence_key" => "handoff-fence://#{run_id}",
            "run_id" => run_id,
            "target" => %{},
            "communication" => %{"kind" => "silence", "reason" => "investigation"},
            "context_candidates" => [],
            "target_cutoff" => %{},
            "settled_at" => 1,
            "product_identity" => %{
              "project_id" => project_id,
              "project_salix_group_id" => router["group_id"],
              "agent_id" => "product-router",
              "salix_agent_id" => router["agent_id"]
            },
            "delegations" => [
              %{"task" => "Inspect original source", "source_refs" => ["source-A"]}
            ]
          },
          payload_overrides
        )
      ]
    )

    {namespace, obligation, project_id}
  end

  defp assert_single_task_trace!(group_id, conversation_id, attrs) do
    assert [%{"conversation_id" => ^conversation_id}] = tasks(group_id)
    assert {:ok, task} = Conversations.get_group_conversation(group_id, conversation_id)
    assert task["source_refs"] == attrs["source_refs"]
    assert task["metadata"]["source"] == "bft_triage"

    assert {:ok, [command]} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    assert command["content"] == [%{"type" => "text", "text" => attrs["content"]}]
    assert command["client_request_id"] == "delegate-task-" <> conversation_id
  end

  defp tasks(group_id) do
    assert {:ok, %{"data" => tasks, "has_more" => false}} =
             Conversations.list_group_conversations(group_id, kind: "agent_task", limit: 10)

    tasks
  end

  defp source_count(agent_id, session_ids, source) do
    Enum.count(session_ids, fn session_id ->
      {:ok, session} = SessionData.read(agent_id, session_id)
      MapSet.member?(session.input_dedupe, source)
    end)
  end
end
