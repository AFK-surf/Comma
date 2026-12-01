defmodule SalixAgent.PromptCacheKeepaliveTest do
  @moduledoc """
  Behavior tests for `SalixAgent.PromptCacheKeepalive` integrated with
  `SalixAgent.InternalSessionActor`, `SalixAgent.Round`, `SalixLlm.Provider`,
  `SalixAgent.LLMMetering`, and `SalixAgent.EventArchive`.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{
    InternalSession,
    InternalSessionFleet,
    InternalSessionStore,
    PromptCacheKeepalive,
    Round
  }

  alias SalixStore.S3

  @session "ses1_0000000000000000951"

  defmodule Resolver do
    @moduledoc false
    def resolve(_agent_id), do: {:ok, SystemsRuntime.PersistentTerm.get({__MODULE__, :route})}
  end

  defmodule NoKnowledge do
    @moduledoc false
    def retrieve(_agent_id, _question, _context), do: {:ok, []}
  end

  defmodule Metering do
    @moduledoc false
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(fact) do
      if SystemsRuntime.PersistentTerm.get({__MODULE__, :free_router_mode}, false) do
        if fact[:model_purpose] == :agent_main do
          {:ok, %{billing_exemption: "free_router_model"}}
        else
          {:error, {:billing_unavailable, %{reason: "missing_agent_main_purpose"}}}
        end
      else
        :ok
      end
    end

    @impl true
    def after_llm_call(fact) do
      if pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test_pid}, nil) do
        SystemsRuntime.Proc.send(pid, {:metered, fact})
      end

      :ok
    end
  end

  defmodule ArchiveRecorder do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def record(fact) do
      if pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test_pid}, nil) do
        SystemsRuntime.Proc.send(pid, {:archived, fact})
      end

      :ok
    end
  end

  defmodule SlowMCPProvider do
    @moduledoc false

    def provider_state(_agent_id), do: {:ok, %{}}

    def dynamic_disclosure_entries(_agent_id) do
      {:ok,
       [
         %{
           "name" => "mcp.slow.wait",
           "summary" => "Slow async tool for keepalive test.",
           "manual" => "Slow async tool for keepalive test.",
           "safety" => "read",
           "input_schema" => %{"type" => "object", "properties" => %{}}
         }
       ]}
    end

    def call_tool(_agent_id, "slow", "wait", _args, _ctx) do
      SystemsClock.sleep(360_000)
      {:ok, %{"content" => "slow tool done", "status" => "completed"}}
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()

    settings = [
      {:salix_store, :s3_backend},
      {:salix_agent, :llm},
      {:salix_agent, :llm_metering_mod},
      {:salix_agent, :llm_resolver},
      {:salix_agent, :event_archive_mod},
      {:salix_agent, :project_knowledge_provider_mod},
      {:salix_agent, :mcp_provider_mod},
      {:salix_agent, :prompt_cache_keepalive},
      {:salix_agent, :session_titles},
      {:req, :default_options}
    ]

    previous = for {app, key} <- settings, do: {app, key, SystemsRuntime.fetch_env(app, key)}

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.PersistentTerm.erase({Resolver, :route})
      SystemsRuntime.PersistentTerm.erase({Metering, :test_pid})
      SystemsRuntime.PersistentTerm.erase({Metering, :free_router_mode})
      SystemsRuntime.PersistentTerm.erase({ArchiveRecorder, :test_pid})

      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> SystemsRuntime.put_env(app, key, value)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)

    if SystemsRuntime.Proc.whereis(S3.Fake) do
      S3.Fake.reset()
    else
      start_supervised!(S3.Fake)
    end

    SystemsRuntime.put_env(:salix_agent, :llm, SalixLlm.Provider)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Metering)
    SystemsRuntime.put_env(:salix_agent, :llm_resolver, Resolver)
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, ArchiveRecorder)
    SystemsRuntime.put_env(:salix_agent, :project_knowledge_provider_mod, NoKnowledge)
    SystemsRuntime.put_env(:salix_agent, :session_titles, false)

    SystemsRuntime.PersistentTerm.put({Metering, :test_pid}, SystemsRuntime.Proc.self())
    SystemsRuntime.PersistentTerm.put({ArchiveRecorder, :test_pid}, SystemsRuntime.Proc.self())

    agent = SalixAgent.TestSupport.new_agent_id()
    group_id = SalixStore.Ids.group_id_from_agent!(agent)
    tenant = SalixStore.Ids.tenant_id_from_group!(group_id)

    record =
      SalixAgent.TestSupport.create_control_agent!(agent, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "router"
      })

    {:ok, session} = SalixStore.RuntimeIds.persisted_router_session_id(record)

    {:ok, agent: agent, tenant: tenant, session: session}
  end

  test "reuses exact chat wire prefix with max_tokens=1, bounds pings, keeps history clean, and archives identity",
       %{agent: agent, session: session} do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 2,
      min_prompt_tokens: 30_000
    )

    set_route("google-ai-studio/gemini-4-hydrogen")
    requests = install_http_adapter(prompt_tokens: 92_000)

    seed_delivery!(agent, session, 1, "keep this large prefix warm")

    assert {:ok, _ctx, :final} = run_settled_round(agent, session)

    history_after_round = session_messages(agent, session)

    {:ok, actor_pid} = InternalSessionFleet.ensure_started(agent, session)
    state_after_round = :sys.get_state(actor_pid)

    assert state_after_round.prompt_cache_keepalive.timer != nil,
           "expected keepalive timer armed, got: #{inspect(state_after_round.prompt_cache_keepalive)}"

    # Not fired before 4m45s
    settle_after(284_000)
    assert length(recorded(requests)) == 1

    # Fires Ping #1 right at 4m45s
    settle_after(1_000)
    assert length(recorded(requests)) == 2

    # Fires Ping #2 after another 4m45s
    settle_after(285_000)
    assert length(recorded(requests)) == 3

    # Stop-loss cap (max_pings=2): no Ping #3 even after another 10 minutes idle
    settle_after(600_000)
    assert length(recorded(requests)) == 3

    [round_req, ping1_req, ping2_req] = recorded(requests)

    assert round_req.body["stream"] == true
    assert ping1_req.body["stream"] == false
    assert ping1_req.body["max_tokens"] == 1
    refute Map.has_key?(ping1_req.body, "stream_options")
    refute Map.has_key?(ping1_req.body, "max_completion_tokens")

    # Byte-for-byte prefix preservation: messages & tools match the real round verbatim.
    assert ping1_req.body["messages"] == round_req.body["messages"]
    assert ping1_req.body["tools"] == round_req.body["tools"]
    assert ping2_req.body["messages"] == round_req.body["messages"]
    assert ping2_req.body["tools"] == round_req.body["tools"]
    assert ping2_req.body["max_tokens"] == 1

    # Out-of-band keepalive must never pollute InternalSessionStore.
    assert session_messages(agent, session) == history_after_round

    # Metering carries dedicated entrypoint + full agent/session/round attribution.
    metered = drain_messages(:metered)
    keepalive_metered = Enum.filter(metered, &(&1[:entrypoint] == "cache_keepalive"))
    assert length(keepalive_metered) == 2

    assert Enum.map(keepalive_metered, & &1[:round_id]) == ["keepalive:1", "keepalive:2"]

    for fact <- keepalive_metered do
      assert fact[:actor_type] == "system"
      assert fact[:salix_agent_id] == agent
      assert fact[:session_id] == session
      assert fact[:status] == "ok"
    end

    # Synthetic keepalive pings skip EventArchive so they neither duplicate
    # multi-MB contexts nor leave unredeemed seq holes if killed in flight.
    archived = drain_messages(:archived)

    keepalive_archived =
      Enum.filter(archived, fn fact ->
        round_id = fact[:round_id] || fact["round_id"]
        is_binary(round_id) and String.starts_with?(round_id, "keepalive:")
      end)

    assert keepalive_archived == []
    assert PromptCacheKeepalive.in_flight_count() == 0
  end

  test "cancels keepalive when a real delivery wakes the session and re-arms after the new round",
       %{agent: agent, session: session} do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 2,
      min_prompt_tokens: 30_000,
      model_prefixes: ["gemini-4-"]
    )

    set_route("gemini-4-hydrogen")
    requests = install_http_adapter(prompt_tokens: 80_000)

    seed_delivery!(agent, session, 1, "turn 1")
    assert {:ok, _ctx, :final} = run_settled_round(agent, session)
    assert length(recorded(requests)) == 1

    # Advance 2 minutes (still before 4m45s), then wake with a real delivery.
    settle_after(120_000)
    assert length(recorded(requests)) == 1

    assert {:ok, :created} =
             SalixAgent.deliver(
               agent,
               %{
                 content: "turn 2 wakes early",
                 session_id: session,
                 role: "user",
                 created_at: SystemsClock.system_time(:second)
               },
               source_message_id: "keepalive:wake:2"
             )

    # Settle turn 2 (streamed) without advancing past turn 2's fresh 4m45s timer.
    settle()
    assert length(recorded(requests)) == 2

    # Advancing 200s passes turn 1's old 285s deadline (120s+200s=320s), proving turn 1's timer was cancelled.
    settle_after(200_000)
    assert length(recorded(requests)) == 2

    # Advancing the remaining 85s fires the freshly armed ping after turn 2.
    settle_after(85_000)
    assert length(recorded(requests)) == 3

    [turn1, turn2, ping_after_turn2] = recorded(requests)
    assert turn1.body["stream"] == true
    assert turn2.body["stream"] == true
    assert ping_after_turn2.body["stream"] == false
    assert ping_after_turn2.body["max_tokens"] == 1
    # The ping after turn 2 carries turn 2's updated prefix, not stale turn 1's.
    assert ping_after_turn2.body["messages"] == turn2.body["messages"]
    refute ping_after_turn2.body["messages"] == turn1.body["messages"]
  end

  test "does not arm for ineligible models or prompts smaller than min_prompt_tokens", %{
    agent: agent,
    session: session
  } do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 30,
      max_pings: 2,
      min_prompt_tokens: 30_000,
      model_prefixes: ["gemini-4-"]
    )

    # 1. Non-Gemini-4 model with large prompt -> skip.
    set_route("deepseek/deepseek-v4.1-flash-1017")
    requests = install_http_adapter(prompt_tokens: 120_000)

    seed_delivery!(agent, session, 1, "deepseek turn")
    assert {:ok, _ctx, :final} = Round.run(%{agent_id: agent, session_id: session}, session)
    settle_refute_receive({:metered, %{entrypoint: "cache_keepalive"}}, 120)
    assert length(recorded(requests)) == 1

    # 2. Gemini-4 model below prompt threshold -> skip.
    agent2 = SalixAgent.TestSupport.new_agent_id()
    group2 = SalixStore.Ids.group_id_from_agent!(agent2)
    tenant2 = SalixStore.Ids.tenant_id_from_group!(group2)

    record2 =
      SalixAgent.TestSupport.create_control_agent!(agent2, %{
        tenant_id: tenant2,
        group_id: group2,
        role: "router"
      })

    {:ok, session2} = SalixStore.RuntimeIds.persisted_router_session_id(record2)
    set_route("gemini-4-hydrogen")
    requests2 = install_http_adapter(prompt_tokens: 12_000)

    seed_delivery!(agent2, session2, 1, "small hydrogen turn")
    assert {:ok, _ctx, :final} = Round.run(%{agent_id: agent2, session_id: session2}, session2)
    settle_refute_receive({:metered, %{entrypoint: "cache_keepalive"}}, 120)
    assert length(recorded(requests2)) == 1
  end

  test "prefix overrides replace the default and still respect the served protocol",
       %{agent: agent, session: session} do
    opts = %{"catalog_model" => " example/Custom-Model "}
    pending = %{llm_opts: opts, request_input: [%{"role" => "user", "content" => "hi"}]}
    usage = %{"prompt_tokens" => 50_000}
    identity = %{agent_id: agent, session_id: session}

    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive, %{
      "model_prefixes" => ["CUSTOM-"]
    })

    state =
      PromptCacheKeepalive.arm(
        PromptCacheKeepalive.new(),
        pending,
        {:final, "ok", %{"usage" => usage}},
        identity
      )

    assert is_reference(state.timer)
    PromptCacheKeepalive.cancel(state)

    assert PromptCacheKeepalive.arm(
             PromptCacheKeepalive.new(),
             pending,
             {:final, "ok", %{"usage" => usage, "protocol" => "anthropic"}},
             identity
           ).timer == nil

    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive, model_prefixes: [])

    assert PromptCacheKeepalive.arm(
             PromptCacheKeepalive.new(),
             put_in(pending, [:llm_opts, "catalog_model"], "gemini-4-hydrogen"),
             {:final, "ok", %{"usage" => usage}},
             identity
           ).timer == nil
  end

  test "fails open on provider error: stops pinging without hurting future real turns", %{
    agent: agent,
    session: session
  } do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 3,
      min_prompt_tokens: 30_000,
      model_prefixes: ["gemini-4-"]
    )

    set_route("gemini-4-hydrogen")
    requests = install_http_adapter(prompt_tokens: 90_000, fail_ping: true)

    seed_delivery!(agent, session, 1, "turn before failing ping")
    assert {:ok, _ctx, :final} = run_settled_round(agent, session)

    # Ping #1 fails with HTTP 500 -> keepalive stops immediately (no Ping #2 even after 10m).
    settle_after(285_000)
    assert length(recorded(requests)) == 2
    settle_after(600_000)
    assert length(recorded(requests)) == 2

    # Session remains completely healthy for subsequent real deliveries.
    assert {:ok, :created} =
             SalixAgent.deliver(
               agent,
               %{
                 content: "real turn after failed ping",
                 session_id: session,
                 role: "user",
                 created_at: SystemsClock.system_time(:second)
               },
               source_message_id: "keepalive:after_error"
             )

    settle()
    assert length(recorded(requests)) == 3
    third = Enum.at(recorded(requests), 2)
    assert third.body["stream"] == true
  end

  test "armed keepalive timer does not block SessionResidency eviction and cancels on terminate",
       %{agent: agent, session: session} do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 3,
      min_prompt_tokens: 30_000,
      model_prefixes: ["gemini-4-"]
    )

    set_route("gemini-4-hydrogen")
    requests = install_http_adapter(prompt_tokens: 90_000)

    seed_delivery!(agent, session, 1, "evictable session")
    assert {:ok, _ctx, :final} = run_settled_round(agent, session)

    {:ok, pid} = InternalSessionFleet.ensure_started(agent, session)
    ref = SystemsRuntime.Proc.monitor(pid)

    with_memory_pressure(fn ->
      assert eventually(fn ->
               SalixAgent.SessionResidency.second_chance(pid)
               SystemsRuntime.Proc.send(pid, :residency_evict)
               not SystemsRuntime.Proc.alive?(pid)
             end)
    end)

    settle_receive({:DOWN, ^ref, :process, ^pid, :normal})
    # No orphaned ping fires after actor eviction even after 10 minutes.
    settle_after(600_000)
    assert length(recorded(requests)) == 1
  end

  test "neutral message list payload (catalog/mock routes) builds keepalive with exact messages and specs" do
    msgs = [
      %{"role" => "system", "content" => "You are a router."},
      %{"role" => "user", "content" => "Check status"}
    ]

    specs = [%{"name" => "end_turn", "parameters" => %{"type" => "object"}}]

    assert {:ok, ^msgs, ^specs} = PromptCacheKeepalive.build_ping_request(msgs, specs)
    assert :skip = PromptCacheKeepalive.build_ping_request([], specs)

    assert :skip =
             PromptCacheKeepalive.build_ping_request(
               {:encoded_provider_request, "anthropic", ~s({"messages":[{"role":"user"}]})},
               specs
             )
  end

  test "stops pinging when superseded runtime is aborted or a ping reports a cache miss",
       %{agent: agent, session: session} do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 3,
      min_prompt_tokens: 30_000,
      model_prefixes: ["gemini-4-"]
    )

    # 1. Superseded runtime abort stops the session actor and cancels keepalive pings.
    set_route("gemini-4-hydrogen")
    requests = install_http_adapter(prompt_tokens: 90_000)

    seed_delivery!(agent, session, 1, "owned turn")
    assert {:ok, _ctx, :final} = run_settled_round(agent, session)
    assert length(recorded(requests)) == 1

    :ok = SalixAgent.Fleet.abort_agent_runtime(agent, 999, :superseded_test)
    settle_after(600_000)
    assert length(recorded(requests)) == 1

    # 2. A ping that returns cached_tokens == 0 stops further pings immediately.
    agent2 = SalixAgent.TestSupport.new_agent_id()
    group2 = SalixStore.Ids.group_id_from_agent!(agent2)
    tenant2 = SalixStore.Ids.tenant_id_from_group!(group2)

    record2 =
      SalixAgent.TestSupport.create_control_agent!(agent2, %{
        tenant_id: tenant2,
        group_id: group2,
        role: "router"
      })

    {:ok, session2} = SalixStore.RuntimeIds.persisted_router_session_id(record2)
    requests2 = install_http_adapter(prompt_tokens: 90_000, ping_cached_tokens: 0)

    seed_delivery!(agent2, session2, 1, "turn before cache miss ping")
    assert {:ok, _ctx, :final} = run_settled_round(agent2, session2)
    assert length(recorded(requests2)) == 1

    # Ping #1 runs and observes 0 cached tokens -> no Ping #2 even after 10 minutes.
    settle_after(285_000)
    assert length(recorded(requests2)) == 2
    settle_after(600_000)
    assert length(recorded(requests2)) == 2
  end

  test "workers do not keepalive after :final, but keepalive while waiting on async tools and stop once :final settles" do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 3,
      min_prompt_tokens: 30_000,
      model_prefixes: ["gemini-4-"]
    )

    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, SlowMCPProvider)
    set_route("gemini-4-hydrogen")

    # 1. Completed worker (:final) must NOT arm keepalive.
    worker1 = SalixAgent.TestSupport.new_agent_id()
    group1 = SalixStore.Ids.group_id_from_agent!(worker1)
    tenant1 = SalixStore.Ids.tenant_id_from_group!(group1)

    SalixAgent.TestSupport.create_control_agent!(worker1, %{
      tenant_id: tenant1,
      group_id: group1,
      role: "worker"
    })

    requests1 = install_http_adapter(prompt_tokens: 90_000)
    seed_delivery!(worker1, @session, 1, "one-shot worker task")
    assert {:ok, _ctx, :final} = Round.run(%{agent_id: worker1, session_id: @session}, @session)

    {:ok, actor1} = InternalSessionFleet.ensure_started(worker1, @session)
    assert :sys.get_state(actor1).prompt_cache_keepalive.timer == nil

    settle_after(600_000)
    assert length(recorded(requests1)) == 1

    # 2. Worker waiting on a slow async tool keeps cache warm, then stops once :final settles.
    worker2 = SalixAgent.TestSupport.new_agent_id()
    group2 = SalixStore.Ids.group_id_from_agent!(worker2)
    tenant2 = SalixStore.Ids.tenant_id_from_group!(group2)

    SalixAgent.TestSupport.create_control_agent!(worker2, %{
      tenant_id: tenant2,
      group_id: group2,
      role: "worker"
    })

    session2 = "ses1_0000000000000000954"
    requests2 = install_http_adapter(prompt_tokens: 95_000, first_turn_slow_tool: true)
    seed_delivery!(worker2, session2, 1, "run slow tool then finish")

    assert {:ok, _ctx, {:async_tools_started, _pending}} =
             Round.run(%{agent_id: worker2, session_id: session2}, session2)

    {:ok, actor2} = InternalSessionFleet.ensure_started(worker2, session2)
    keepalive_state = :sys.get_state(actor2).prompt_cache_keepalive
    assert keepalive_state.timer != nil
    assert keepalive_state.scope == :async_wait

    # At 4m45s (tool still running until 6m00s), Ping #1 fires to keep the prefix warm.
    settle_after(285_000)
    assert length(recorded(requests2)) == 2
    assert Enum.at(recorded(requests2), 1).body["max_tokens"] == 1

    # At 6m00s, the slow async tool completes and triggers Round 2 (:final).
    settle_after(75_000)
    assert length(recorded(requests2)) == 3
    assert Enum.at(recorded(requests2), 2).body["stream"] == true

    # After :final settles, keepalive is disarmed and does not fire again even after 10m idle.
    assert :sys.get_state(actor2).prompt_cache_keepalive.timer == nil
    settle_after(600_000)
    assert length(recorded(requests2)) == 3
  end

  test "preserves raw JSON key order byte-for-byte, keeps max_tokens=1 on mixed-key opts, and enforces byte/protocol bounds" do
    # 1. Mixed-key llm_opts must never let a string "max_tokens" shadow :max_tokens => 1.
    mixed_opts = %{
      "max_tokens" => 65_536,
      "max_completion_tokens" => 65_536,
      "model" => "gemini-4-hydrogen",
      :protocol => "chat_completions",
      :api_key => "sk-mixed"
    }

    ping_opts = PromptCacheKeepalive.build_ping_llm_opts(mixed_opts, nil, 30_000)
    resolved = SalixLlm.ProviderConfig.resolve(ping_opts)
    assert resolved.max_tokens == 1
    assert SalixLlm.Http.receive_timeout(ping_opts) == 30_000
    assert ping_opts["model_purpose"] == :agent_main
    assert ping_opts["exclude_protocols"] == ["anthropic"]

    # 2. Raw wire JSON patching preserves nested key order byte-for-byte without re-encoding.
    raw_messages =
      ~s("messages":[{"role":"user","z_field":"keep","a_field":"order","quote":"a\\"b\\\\c"}])

    raw_tools =
      ~s("tools":[{"type":"function","function":{"z_name":"t","a_params":{"z":1,"a":2}}}])

    raw_body =
      ~s({"model":"gemini-4-hydrogen",#{raw_messages},#{raw_tools},"stream":true,"stream_options":{"include_usage":true},"max_tokens":65536,"max_completion_tokens":65536})

    assert {:ok, {:encoded_provider_request, "chat", patched_json}, []} =
             PromptCacheKeepalive.build_ping_request(
               {:encoded_provider_request, "chat", raw_body},
               []
             )

    assert String.contains?(patched_json, raw_messages)
    assert String.contains?(patched_json, raw_tools)
    decoded = Jason.decode!(patched_json)
    assert decoded["stream"] == false
    assert decoded["max_tokens"] == 1
    refute Map.has_key?(decoded, "stream_options")
    refute Map.has_key?(decoded, "max_completion_tokens")

    # 3. Anthropic protocol routes and oversized payloads are skipped.
    anthropic_pending = %{
      llm_opts: %{"model" => "gemini-4-hydrogen", "protocol" => "anthropic"},
      request_input: [%{"role" => "user", "content" => "hi"}],
      specs: []
    }

    large_resp = {:final, "ok", %{"usage" => %{"prompt_tokens" => 50_000}}}

    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      max_request_bytes: 64
    )

    assert PromptCacheKeepalive.arm(
             PromptCacheKeepalive.new(),
             anthropic_pending,
             large_resp,
             %{agent_id: "agt1_test", session_id: @session}
           ).timer == nil

    oversized_pending = %{
      llm_opts: %{"model" => "gemini-4-hydrogen", "protocol" => "chat_completions"},
      request_input: {:encoded_provider_request, "chat", raw_body},
      specs: []
    }

    assert PromptCacheKeepalive.arm(
             PromptCacheKeepalive.new(),
             oversized_pending,
             large_resp,
             %{agent_id: "agt1_test", session_id: @session}
           ).timer == nil
  end

  test "propagates model_purpose and free_router_model exemption, stops when usage is missing, cancels on session_written_elsewhere, and kills in-flight pings on wake",
       %{agent: agent, session: session} do
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 3,
      min_prompt_tokens: 30_000,
      model_prefixes: ["gemini-4-"]
    )

    # 1. Free Router exemption flows through LLM.do_metered_call/4 (model_purpose: :agent_main + capture_decision).
    SystemsRuntime.PersistentTerm.put({Metering, :free_router_mode}, true)
    set_route("gemini-4-hydrogen")
    requests = install_http_adapter(prompt_tokens: 90_000)

    seed_delivery!(agent, session, 1, "free router turn")
    assert {:ok, _ctx, :final} = run_settled_round(agent, session)

    settle_after(285_000)
    assert length(recorded(requests)) == 2

    keepalive_facts =
      drain_messages(:metered)
      |> Enum.filter(&(&1[:entrypoint] == "cache_keepalive"))

    assert [%{model_purpose: :agent_main, billing_exemption: "free_router_model", status: "ok"}] =
             keepalive_facts

    # 2. :session_written_elsewhere cancels keepalive so stale prefixes are never pinged.
    {:ok, actor_pid} = InternalSessionFleet.ensure_started(agent, session)
    SystemsRuntime.Proc.send(actor_pid, {:session_written_elsewhere, session})
    settle_after(600_000)
    assert length(recorded(requests)) == 2

    # 3. Missing usage on ping response is fail-closed (stops further pings).
    SystemsRuntime.PersistentTerm.put({Metering, :free_router_mode}, false)
    agent2 = SalixAgent.TestSupport.new_agent_id()
    group2 = SalixStore.Ids.group_id_from_agent!(agent2)
    tenant2 = SalixStore.Ids.tenant_id_from_group!(group2)

    record2 =
      SalixAgent.TestSupport.create_control_agent!(agent2, %{
        tenant_id: tenant2,
        group_id: group2,
        role: "router"
      })

    {:ok, session2} = SalixStore.RuntimeIds.persisted_router_session_id(record2)
    requests2 = install_http_adapter(prompt_tokens: 90_000, omit_ping_usage: true)

    seed_delivery!(agent2, session2, 1, "turn before missing usage ping")
    assert {:ok, _ctx, :final} = run_settled_round(agent2, session2)
    settle_after(285_000)
    assert length(recorded(requests2)) == 2
    settle_after(600_000)
    assert length(recorded(requests2)) == 2

    # 4. Real delivery kills an in-flight ping task immediately (even if actor is replaced).
    agent3 = SalixAgent.TestSupport.new_agent_id()
    group3 = SalixStore.Ids.group_id_from_agent!(agent3)
    tenant3 = SalixStore.Ids.tenant_id_from_group!(group3)

    record3 =
      SalixAgent.TestSupport.create_control_agent!(agent3, %{
        tenant_id: tenant3,
        group_id: group3,
        role: "router"
      })

    {:ok, session3} = SalixStore.RuntimeIds.persisted_router_session_id(record3)
    test_pid = SystemsRuntime.Proc.self()

    _requests3 =
      install_http_adapter(
        prompt_tokens: 90_000,
        block_ping: true,
        notify_ping_pid: test_pid
      )

    seed_delivery!(agent3, session3, 1, "turn before slow ping")
    assert {:ok, _ctx, :final} = run_settled_round(agent3, session3)

    # Advance to 4m45s so Ping #1 starts and blocks waiting for an HTTP response.
    settle_after(285_000)
    settle_receive({:ping_started, ping_pid})
    ref = SystemsRuntime.Proc.monitor(ping_pid)
    assert SystemsRuntime.Proc.alive?(ping_pid)

    assert {:ok, :created} =
             SalixAgent.deliver(
               agent3,
               %{
                 content: "wake kills in-flight ping",
                 session_id: session3,
                 role: "user",
                 created_at: SystemsClock.system_time(:second)
               },
               source_message_id: "keepalive:kill_in_flight"
             )

    settle_receive({:DOWN, ^ref, :process, ^ping_pid, :killed})
    assert eventually(fn -> PromptCacheKeepalive.in_flight_count() == 0 end)

    # Stop earlier test agents so their re-armed 285s keepalive timers do not
    # fire alongside agent4's max_concurrent_pings=1 check below.
    SalixAgent.TestSupport.stop_all_agents()

    # 5. Unified SystemsClock deadline kills a hung ping across any transport,
    # disarms keepalive, and releases the concurrency slot.
    SystemsRuntime.put_env(:salix_agent, :prompt_cache_keepalive,
      enabled: true,
      interval_ms: 285_000,
      max_pings: 3,
      min_prompt_tokens: 30_000,
      ping_timeout_ms: 15_000,
      max_concurrent_pings: 1,
      model_prefixes: ["gemini-4-"]
    )

    agent4 = SalixAgent.TestSupport.new_agent_id()
    group4 = SalixStore.Ids.group_id_from_agent!(agent4)
    tenant4 = SalixStore.Ids.tenant_id_from_group!(group4)

    record4 =
      SalixAgent.TestSupport.create_control_agent!(agent4, %{
        tenant_id: tenant4,
        group_id: group4,
        role: "router"
      })

    {:ok, session4} = SalixStore.RuntimeIds.persisted_router_session_id(record4)

    requests4 =
      install_http_adapter(
        prompt_tokens: 90_000,
        block_ping: true,
        notify_ping_pid: test_pid
      )

    seed_delivery!(agent4, session4, 1, "turn before hung ping")
    assert {:ok, _ctx, :final} = run_settled_round(agent4, session4)

    settle_after(285_000)
    settle_receive({:ping_started, hung_pid})
    hung_ref = SystemsRuntime.Proc.monitor(hung_pid)
    assert PromptCacheKeepalive.in_flight_count() == 1

    # Advancing past ping_timeout_ms (15s) kills the hung ping, releases the slot, and stops keepalive.
    settle_after(15_000)
    settle_receive({:DOWN, ^hung_ref, :process, ^hung_pid, :killed})
    assert eventually(fn -> PromptCacheKeepalive.in_flight_count() == 0 end)

    # No Ping #2 fires after timeout even 10 minutes later.
    settle_after(600_000)
    assert length(recorded(requests4)) == 2
  end

  # ---- helpers ----

  # A direct `:final` round replies before the driver's post-round `:reprocess`
  # pass runs to idle. Settling here keeps the subsequent `settle_after/1` from
  # firing the 4m45s keepalive timer while that immediate `:process` pass is
  # still queued in the actor's mailbox.
  defp run_settled_round(agent, session) do
    result = Round.run(%{agent_id: agent, session_id: session}, session)
    settle()
    result
  end

  defp set_route(model) do
    SystemsRuntime.PersistentTerm.put({Resolver, :route}, %{
      "protocol" => "chat_completions",
      "model" => model,
      "base_url" => "http://127.0.0.1:19999/v1",
      "api_key" => "sk-test-keepalive"
    })
  end

  defp seed_delivery!(agent, session_id, msg_id, content) do
    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(agent, session_id, [
        %{"type" => "session_created", "session_id" => session_id, "platform" => "raft"},
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => session_id,
          "message_id" => msg_id,
          "content" => content
        },
        %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => msg_id}
      ])
  end

  defp session_messages(agent, session_id) do
    InternalSessionStore.with_session(agent, session_id, &InternalSession.get(&1, :messages))
  end

  defp install_http_adapter(opts) do
    prompt_tokens = Keyword.fetch!(opts, :prompt_tokens)
    fail_ping = Keyword.get(opts, :fail_ping, false)
    omit_ping_usage = Keyword.get(opts, :omit_ping_usage, false)
    block_ping = Keyword.get(opts, :block_ping, false)
    notify_ping_pid = Keyword.get(opts, :notify_ping_pid)
    first_turn_slow_tool = Keyword.get(opts, :first_turn_slow_tool, false)
    ping_cached_tokens = Keyword.get(opts, :ping_cached_tokens, max(prompt_tokens - 2_049, 0))
    {:ok, log} = Agent.start_link(fn -> [] end)

    adapter = fn request ->
      raw_body = IO.iodata_to_binary(request.body)
      body = Jason.decode!(raw_body)

      count =
        Agent.get_and_update(log, fn list ->
          next = list ++ [%{url: URI.to_string(request.url), body: body, raw_body: raw_body}]
          {length(next), next}
        end)

      if request.into do
        if first_turn_slow_tool and count == 1 do
          stream_tool_call_response(
            request,
            prompt_tokens,
            "call_slow_1",
            "call",
            %{"tool" => "mcp.slow.wait", "params" => %{}}
          )
        else
          stream_end_turn_response(request, prompt_tokens)
        end
      else
        if is_pid(notify_ping_pid) do
          SystemsRuntime.Proc.send(notify_ping_pid, {:ping_started, SystemsRuntime.Proc.self()})
        end

        if block_ping do
          receive do
            :release_ping -> :ok
          end
        end

        if fail_ping do
          {request,
           Req.Response.new(
             status: 500,
             headers: %{"content-type" => ["application/json"]},
             body: Jason.encode!(%{"error" => %{"message" => "synthetic ping failure"}})
           )}
        else
          ping_ok_response(request, prompt_tokens, ping_cached_tokens, omit_ping_usage)
        end
      end
    end

    Req.default_options(adapter: adapter, retry: false)
    log
  end

  defp recorded(log), do: Agent.get(log, & &1)

  defp stream_end_turn_response(request, prompt_tokens) do
    stream_tool_call_response(
      request,
      prompt_tokens,
      "call_end_turn_1",
      "end_turn",
      %{"outcome" => "done", "no_reply" => true}
    )
  end

  defp stream_tool_call_response(request, prompt_tokens, call_id, name, args_map) do
    args = Jason.encode!(args_map)

    chunks = [
      "data: " <>
        Jason.encode!(%{
          "choices" => [
            %{
              "index" => 0,
              "delta" => %{
                "role" => "assistant",
                "tool_calls" => [
                  %{
                    "index" => 0,
                    "id" => call_id,
                    "type" => "function",
                    "function" => %{"name" => name, "arguments" => args}
                  }
                ]
              }
            }
          ]
        }) <> "\n\n",
      "data: " <>
        Jason.encode!(%{
          "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "tool_calls"}],
          "usage" => %{
            "prompt_tokens" => prompt_tokens,
            "completion_tokens" => 10,
            "total_tokens" => prompt_tokens + 10
          }
        }) <> "\n\n",
      "data: [DONE]\n\n"
    ]

    response =
      Req.Response.new(status: 200, body: "", headers: %{"content-type" => ["text/event-stream"]})

    Enum.reduce(chunks, {request, response}, fn chunk, acc ->
      {_, acc} = request.into.({:data, chunk}, acc)
      acc
    end)
  end

  defp ping_ok_response(request, prompt_tokens, cached, omit_usage) do
    base = %{
      "id" => "chatcmpl-keepalive",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => "."},
          "finish_reason" => "length"
        }
      ]
    }

    payload =
      if omit_usage do
        base
      else
        Map.put(base, "usage", %{
          "prompt_tokens" => prompt_tokens,
          "completion_tokens" => 1,
          "total_tokens" => prompt_tokens + 1,
          "prompt_tokens_details" => %{"cached_tokens" => cached}
        })
      end

    {request,
     Req.Response.new(
       status: 200,
       headers: %{"content-type" => ["application/json"]},
       body: Jason.encode!(payload)
     )}
  end

  defp drain_messages(tag, acc \\ []) do
    receive do
      {^tag, payload} -> drain_messages(tag, [payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp eventually(fun, _timeout_ms \\ 1_000), do: settle_until(fun)

  defp with_memory_pressure(fun) do
    controller = SystemsRuntime.Proc.whereis(SalixAgent.SessionResidency)
    :sys.suspend(controller, :infinity)
    previous = :ets.lookup(SalixAgent.SessionResidency, :pressure)

    try do
      :ets.insert(SalixAgent.SessionResidency, {:pressure, :high})
      fun.()
    after
      :ets.delete(SalixAgent.SessionResidency, :pressure)
      :ets.insert(SalixAgent.SessionResidency, previous)
      :sys.resume(controller, :infinity)
    end
  end
end
