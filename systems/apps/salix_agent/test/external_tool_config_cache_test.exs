defmodule SalixAgent.ExternalToolConfigCacheTest do
  use SystemsClock.Case, async: false

  require SystemsRuntime.Proc

  alias SalixAgent.{Control, ExternalToolCall, ExternalToolConfigCache, RoundConfig}

  defmodule CountingImProvider do
    def discovery_catalog(agent_id, context) do
      if counter = SystemsRuntime.get_env(:salix_agent, :ext_cache_test_im_counter) do
        :counters.add(counter, 1, 1)
      end

      case SystemsRuntime.get_env(:salix_agent, :ext_cache_test_im_mode, :ok) do
        :unavailable ->
          {:error, :im_unavailable}

        :partial ->
          {:ok,
           %{
             connects: [%{"connect_id" => "internal", "provider" => "internal"}],
             manuals: %{
               "internal" => %{
                 "apis" => [
                   %{"name" => "internal.send_message", "description" => "send"}
                 ]
               }
             },
             unknown_providers: ["slack"],
             partial?: true
           }}

        :ok ->
          origin = SalixStore.ActingPerson.origin(context) || %{}

          delegated_apis =
            case origin["delegated_op"] do
              op when is_binary(op) and op != "" ->
                [%{"name" => "slack." <> op, "description" => "delegated " <> op}]

              _ ->
                []
            end

          connects =
            [%{"connect_id" => "internal", "provider" => "internal"}] ++
              if(delegated_apis != [],
                do: [%{"connect_id" => "sl_delegated", "provider" => "slack"}],
                else: []
              )

          manuals =
            %{
              "internal" => %{
                "apis" => [
                  %{"name" => "internal.send_message", "description" => "send"},
                  %{"name" => "internal.read_conversation", "description" => "read"}
                ]
              }
            }
            |> then(fn m ->
              if delegated_apis != [],
                do: Map.put(m, "slack", %{"apis" => delegated_apis}),
                else: m
            end)

          {:ok,
           %{connects: connects, manuals: manuals, unknown_providers: [], agent_id: agent_id}}
      end
    end
  end

  defmodule CountingMcpProvider do
    def snapshot(_agent_id) do
      if counter = SystemsRuntime.get_env(:salix_agent, :ext_cache_test_mcp_counter) do
        :counters.add(counter, 1, 1)
      end

      case SystemsRuntime.get_env(:salix_agent, :ext_cache_test_mcp_mode, :ok) do
        :unavailable ->
          {:ok, %{status: :unavailable, provider_state: %{}, entries: []}}

        :ok ->
          {:ok, %{status: :ok, provider_state: %{}, entries: []}}
      end
    end
  end

  setup do
    prev_im = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    prev_mcp = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)
    prev_ttl = SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_ttl_ms)
    prev_max = SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_max_entries)

    prev_max_flight =
      SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_max_in_flight)

    prev_build_timeout =
      SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_build_timeout_ms)

    ExternalToolConfigCache.clear()
    SalixAgent.TestSupport.stop_all_agents()

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "router",
        "name" => "Router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "worker",
        "name" => "Worker"
      })

    on_exit(fn ->
      ExternalToolConfigCache.clear()
      restore_env(:im_provider_mod, prev_im)
      restore_env(:mcp_provider_mod, prev_mcp)
      restore_env(:external_tool_config_cache_ttl_ms, prev_ttl)
      restore_env(:external_tool_config_cache_max_entries, prev_max)
      restore_env(:external_tool_config_cache_max_in_flight, prev_max_flight)
      restore_env(:external_tool_config_cache_build_timeout_ms, prev_build_timeout)
      SystemsRuntime.delete_env(:salix_agent, :ext_cache_test_im_counter)
      SystemsRuntime.delete_env(:salix_agent, :ext_cache_test_im_mode)
      SystemsRuntime.delete_env(:salix_agent, :ext_cache_test_mcp_counter)
      SystemsRuntime.delete_env(:salix_agent, :ext_cache_test_mcp_mode)
    end)

    %{tenant: tenant, group: group, router: router, worker: worker}
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)

  defp tool_names(config) do
    config.tool_disclosure["tools"]
    |> List.wrap()
    |> Enum.map(& &1["name"])
  end

  test "single-flight coalesces 6 concurrent cold builds and warm hits skip rebuilding" do
    builds = :counters.new(1, [])
    test_pid = SystemsRuntime.Proc.self()
    control = %{tenant_id: "t1", group_id: "g1", purpose: nil}

    build_fn = fn ->
      count = :counters.add(builds, 1, 1)
      _ = count
      SystemsRuntime.Proc.send(test_pid, {:build_started, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :release_build -> {:ok, %{tenant_id: "t1", group_id: "g1", purpose: nil, seq: 1}, true}
      end
    end

    tasks =
      for _ <- 1..6 do
        SystemsRuntime.TaskSupervisor.async_nolink(SalixAgent.TaskSup, fn ->
          ExternalToolConfigCache.get_or_build("agt_sf", "router", control, build_fn)
        end)
      end

    builder_pid =
      SystemsRuntime.Proc.receive do
        {:build_started, pid} -> pid
      end

    refute_received {:build_started, _}

    SystemsRuntime.Proc.send(builder_pid, :release_build)

    results =
      Enum.map(tasks, fn task ->
        {:ok, res} = SystemsClock.yield(task, 5_000)
        res
      end)

    assert Enum.all?(results, &match?({:ok, %{seq: 1}}, &1))
    assert :counters.get(builds, 1) == 1

    # Subsequent warm hit does not invoke build_fn.
    assert {:ok, %{seq: 1}} =
             ExternalToolConfigCache.get_or_build("agt_sf", "router", control, fn ->
               :counters.add(builds, 1, 1)
               {:ok, %{tenant_id: "t1", group_id: "g1", purpose: nil, seq: 2}, true}
             end)

    assert :counters.get(builds, 1) == 1
  end

  test "shared build runs in a fresh ReadScope and never inherits caller-local scope" do
    control = %{tenant_id: "t1", group_id: "g1", purpose: nil}

    SalixStore.ReadScope.run(fn ->
      {:ok, :stale_caller_value} =
        SalixStore.ReadScope.fetch({:test_scope_key, "agt_rs"}, fn ->
          {:ok, :stale_caller_value}
        end)

      assert {:ok, %{seen: :fresh_read}} =
               ExternalToolConfigCache.get_or_build("agt_rs", "router", control, fn ->
                 {:ok, val} =
                   SalixStore.ReadScope.fetch({:test_scope_key, "agt_rs"}, fn ->
                     {:ok, :fresh_read}
                   end)

                 {:ok, Map.put(control, :seen, val), true}
               end)
    end)
  end

  test "TTL expiry and bounded max_entries eviction work deterministically" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    SystemsRuntime.put_env(:salix_agent, :external_tool_config_cache_ttl_ms, 5_000)
    SystemsRuntime.put_env(:salix_agent, :external_tool_config_cache_max_entries, 2)

    c1 = %{tenant_id: "t1", group_id: "g1", purpose: nil}

    assert {:ok, %{v: 1}} =
             ExternalToolConfigCache.get_or_build("agt_1", "router", c1, fn ->
               {:ok, Map.put(c1, :v, 1), true}
             end)

    SystemsClock.advance(1_000)

    assert {:ok, %{v: 2}} =
             ExternalToolConfigCache.get_or_build("agt_2", "router", c1, fn ->
               {:ok, Map.put(c1, :v, 2), true}
             end)

    assert ExternalToolConfigCache.size() == 2

    # Inserting a 3rd entry evicts the oldest (agt_1).
    SystemsClock.advance(1_000)

    assert {:ok, %{v: 3}} =
             ExternalToolConfigCache.get_or_build("agt_3", "router", c1, fn ->
               {:ok, Map.put(c1, :v, 3), true}
             end)

    assert ExternalToolConfigCache.size() == 2

    # agt_1 was evicted, so it rebuilds.
    assert {:ok, %{v: 10}} =
             ExternalToolConfigCache.get_or_build("agt_1", "router", c1, fn ->
               {:ok, Map.put(c1, :v, 10), true}
             end)

    # Advance past TTL -> agt_1 expires and rebuilds.
    SystemsClock.advance(6_000)

    assert {:ok, %{v: 11}} =
             ExternalToolConfigCache.get_or_build("agt_1", "router", c1, fn ->
               {:ok, Map.put(c1, :v, 11), true}
             end)
  end

  test "discard/1 immediately invalidates cached entries and prevents in-flight stale writes" do
    control = %{tenant_id: "t1", group_id: "g1", purpose: nil}
    test_pid = SystemsRuntime.Proc.self()

    assert {:ok, %{v: 1}} =
             ExternalToolConfigCache.get_or_build("agt_disc", "router", control, fn ->
               {:ok, Map.put(control, :v, 1), true}
             end)

    assert :ok = ExternalToolConfigCache.discard("agt_disc")

    # Start an in-flight build, discard before it finishes, and verify it does NOT populate ETS.
    task =
      SystemsRuntime.TaskSupervisor.async_nolink(SalixAgent.TaskSup, fn ->
        ExternalToolConfigCache.get_or_build("agt_disc", "router", control, fn ->
          SystemsRuntime.Proc.send(test_pid, {:inflight_started, SystemsRuntime.Proc.self()})

          SystemsRuntime.Proc.receive do
            :finish -> {:ok, Map.put(control, :v, :stale), true}
          end
        end)
      end)

    builder_pid =
      SystemsRuntime.Proc.receive do
        {:inflight_started, pid} -> pid
      end

    assert :ok = ExternalToolConfigCache.discard("agt_disc")
    SystemsRuntime.Proc.send(builder_pid, :finish)

    assert {:ok, {:ok, %{v: :stale}}} = SystemsClock.yield(task, 5_000)

    # Next call must miss and rebuild fresh value (not :stale).
    assert {:ok, %{v: :fresh}} =
             ExternalToolConfigCache.get_or_build("agt_disc", "router", control, fn ->
               {:ok, Map.put(control, :v, :fresh), true}
             end)
  end

  test "degraded IM or MCP snapshots and errors are never cached", %{router: router} do
    im_counter = :counters.new(1, [])
    mcp_counter = :counters.new(1, [])
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, CountingImProvider)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, CountingMcpProvider)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_counter, im_counter)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_counter, mcp_counter)

    # Degraded IM (:unavailable) must NOT be cached.
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_mode, :unavailable)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_mode, :ok)

    assert {:ok, _} = ExternalToolCall.runtime_session_config(router["agent_id"], "router", %{})
    assert {:ok, _} = ExternalToolCall.runtime_session_config(router["agent_id"], "router", %{})
    assert :counters.get(im_counter, 1) == 2

    # Degraded MCP (:unavailable) must NOT be cached.
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_mode, :ok)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_mode, :unavailable)

    assert {:ok, _} = ExternalToolCall.runtime_session_config(router["agent_id"], "router", %{})
    assert {:ok, _} = ExternalToolCall.runtime_session_config(router["agent_id"], "router", %{})
    assert :counters.get(mcp_counter, 1) == 4

    # Healthy IM + MCP IS cached: 2 calls -> only 1 additional build.
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_mode, :ok)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_mode, :ok)

    assert {:ok, cfg1} =
             ExternalToolCall.runtime_session_config(router["agent_id"], "router", %{})

    assert {:ok, cfg2} =
             ExternalToolCall.runtime_session_config(router["agent_id"], "router", %{})

    assert :counters.get(im_counter, 1) == 5
    assert :counters.get(mcp_counter, 1) == 5
    assert cfg1.system_prompt == nil
    assert cfg1.skill_projection_revision == nil
    assert cfg1.capability_baseline == nil
    assert cfg1.tool_specs == nil
    assert tool_names(cfg1) == tool_names(cfg2)
    assert "im_api.internal.send_message" in tool_names(cfg1)
  end

  test "strict authorization isolation: trusted_origins, delegated grants, disabled_tools, and inspector_policy never leak",
       %{worker: worker} do
    im_counter = :counters.new(1, [])
    mcp_counter = :counters.new(1, [])
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, CountingImProvider)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, CountingMcpProvider)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_counter, im_counter)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_counter, mcp_counter)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_mode, :ok)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_mode, :ok)

    worker_id = worker["agent_id"]

    # 1. Warm baseline with no trusted_origins -> no delegated slack op.
    assert {:ok, base_cfg} = ExternalToolCall.runtime_session_config(worker_id, "worker", %{})
    refute "im_api.slack.post_message" in tool_names(base_cfg)
    assert :counters.get(mcp_counter, 1) == 1

    # 2. Request with Task-delegated trusted_origin -> gets delegated op without rebuilding MCP.
    delegated_ctx = %{
      source_message_ids: ["src_task_1"],
      trusted_origins: [
        %{
          "provider" => "internal",
          "source_message_id" => "src_task_1",
          "delegated_op" => "post_message"
        }
      ]
    }

    assert {:ok, delegated_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", delegated_ctx)

    assert "im_api.slack.post_message" in tool_names(delegated_cfg)
    # MCP snapshot was reused from cache!
    assert :counters.get(mcp_counter, 1) == 1

    # 3. Subsequent request with NO trusted_origins MUST NOT see the delegated op.
    assert {:ok, clean_cfg} = ExternalToolCall.runtime_session_config(worker_id, "worker", %{})
    refute "im_api.slack.post_message" in tool_names(clean_cfg)

    # 4. Different trusted_origin (triage_investigation) is isolated to that call only.
    triage_ctx = %{
      source_message_ids: ["src_triage_1"],
      trusted_origins: [
        %{
          "provider" => "internal",
          "source_message_id" => "src_triage_1",
          "authority" => %{"integrity" => "command"},
          "triage_investigation" => %{"case_id" => "case_1"}
        }
      ]
    }

    assert {:ok, triage_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", triage_ctx)

    assert triage_cfg.tool_disclosure["triage_investigation"] == true
    refute "im_api.slack.post_message" in tool_names(triage_cfg)

    assert {:ok, after_triage_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", %{})

    refute after_triage_cfg.tool_disclosure["triage_investigation"] == true

    # 5. Live disabled_tools override is applied immediately even with warm cache.
    assert {:ok, current_control} = SalixAgent.AgentRuntimeConfig.resolve(worker_id)
    assert "web.search" in tool_names(clean_cfg)

    disabled_control = Map.put(current_control, :disabled_tools, ["web.search"])

    assert {:ok, disabled_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", %{
               control_record: disabled_control
             })

    refute "web.search" in tool_names(disabled_cfg)
    # Still reused base snapshot (no MCP rebuild), while keeping revision &
    # listed_fingerprints identical to a full cold build!
    assert :counters.get(mcp_counter, 1) == 1

    assert {:ok, cold_disabled_cfg} =
             RoundConfig.build_runtime_session_config(worker_id, "worker", %{
               control_record: disabled_control,
               runtime_kind: :internal
             })

    assert disabled_cfg.tool_disclosure_revision == cold_disabled_cfg.tool_disclosure_revision

    assert disabled_cfg.tool_disclosure["listed_fingerprints"] ==
             cold_disabled_cfg.tool_disclosure["listed_fingerprints"]

    # 6. Live inspector_policy override is applied immediately even with warm cache.
    inspector_policy = %{
      "mode" => "read_only_account",
      "provider" => "slack",
      "connect_id" => "sl_1",
      "artifact_root" => "/tmp/inspector"
    }

    inspector_control = Map.put(current_control, :inspector_policy, inspector_policy)

    assert {:ok, inspector_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", %{
               control_record: inspector_control
             })

    assert inspector_cfg.tool_disclosure["inspector_policy"] == inspector_policy
    refute "web.search" in tool_names(inspector_cfg)

    # Subsequent ordinary call is unaffected.
    assert {:ok, ordinary_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", %{})

    assert ordinary_cfg.tool_disclosure["inspector_policy"] == nil
    assert "web.search" in tool_names(ordinary_cfg)

    # 7. Persisted Control update discards cache immediately.
    mcp_before_update = :counters.get(mcp_counter, 1)

    assert {:ok, _} =
             Control.configure(worker_id, %{"disabled_tools" => ["web.http_request"]})

    assert {:ok, updated_cfg} = ExternalToolCall.runtime_session_config(worker_id, "worker", %{})
    refute "web.http_request" in tool_names(updated_cfg)
    assert :counters.get(mcp_counter, 1) == mcp_before_update + 1

    # 8. Default RoundConfig.build_runtime_session_config still includes prompt artifacts.
    assert {:ok, full_cfg} = RoundConfig.build_runtime_session_config(worker_id, "worker", %{})
    assert is_binary(full_cfg.system_prompt)
    assert is_list(full_cfg.tool_specs)
  end

  test "cached base snapshot matches cold RoundConfig for both Router and Worker without origins",
       %{router: router, worker: worker} do
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, CountingImProvider)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, CountingMcpProvider)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_mode, :ok)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_mode, :ok)

    for {agent, role} <- [{router, "router"}, {worker, "worker"}] do
      agent_id = agent["agent_id"]
      ExternalToolConfigCache.clear()

      assert {:ok, cold_full} =
               RoundConfig.build_runtime_session_config(agent_id, role, %{
                 runtime_kind: :internal
               })

      # Cold external build populates cache; second call reuses cached base inputs.
      assert {:ok, _warm_seed} = ExternalToolCall.runtime_session_config(agent_id, role, %{})
      assert {:ok, cached_fast} = ExternalToolCall.runtime_session_config(agent_id, role, %{})

      assert cached_fast.tool_disclosure_revision == cold_full.tool_disclosure_revision

      assert cached_fast.tool_disclosure["listed_fingerprints"] ==
               cold_full.tool_disclosure["listed_fingerprints"]

      assert MapSet.new(tool_names(cached_fast)) == MapSet.new(tool_names(cold_full))
    end
  end

  test "single-flight build deadline kills stuck build and unblocks key" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    control = %{tenant_id: "t_timeout", group_id: "g_timeout", purpose: nil}
    test_pid = SystemsRuntime.Proc.self()

    stuck_task =
      SystemsRuntime.TaskSupervisor.async_nolink(SalixAgent.TaskSup, fn ->
        ExternalToolConfigCache.get_or_build(
          "agt_stuck",
          "router",
          control,
          fn ->
            SystemsRuntime.Proc.send(test_pid, {:stuck_started, SystemsRuntime.Proc.self()})

            SystemsRuntime.Proc.receive do
              :never -> {:ok, control, true}
            end
          end,
          build_timeout_ms: 2_000,
          timeout_ms: 10_000
        )
      end)

    stuck_pid =
      SystemsRuntime.Proc.receive do
        {:stuck_started, pid} -> pid
      end

    mon = SystemsRuntime.Proc.monitor(stuck_pid)
    SystemsClock.advance(2_000)

    assert {:ok, {:error, :external_tool_config_timeout}} = SystemsClock.yield(stuck_task, 5_000)

    SystemsRuntime.Proc.receive do
      {:DOWN, ^mon, :process, ^stuck_pid, _reason} -> :ok
    end

    # Key is unblocked: subsequent build succeeds immediately and caches.
    assert {:ok, %{ok: true}} =
             ExternalToolConfigCache.get_or_build("agt_stuck", "router", control, fn ->
               {:ok, Map.put(control, :ok, true), true}
             end)
  end

  test "slow build exceeding TTL from start replies to waiters but never publishes to ETS" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    control = %{tenant_id: "t_slow", group_id: "g_slow", purpose: nil}
    test_pid = SystemsRuntime.Proc.self()

    task =
      SystemsRuntime.TaskSupervisor.async_nolink(SalixAgent.TaskSup, fn ->
        ExternalToolConfigCache.get_or_build(
          "agt_slow",
          "router",
          control,
          fn ->
            SystemsRuntime.Proc.send(test_pid, {:slow_started, SystemsRuntime.Proc.self()})

            SystemsRuntime.Proc.receive do
              :finish -> {:ok, Map.put(control, :v, :slow_value), true}
            end
          end,
          ttl_ms: 3_000,
          build_timeout_ms: 10_000,
          timeout_ms: 12_000
        )
      end)

    builder_pid =
      SystemsRuntime.Proc.receive do
        {:slow_started, pid} -> pid
      end

    # Advance past the 3s TTL before the build finishes.
    SystemsClock.advance(3_500)
    SystemsRuntime.Proc.send(builder_pid, :finish)

    assert {:ok, {:ok, %{v: :slow_value}}} = SystemsClock.yield(task, 5_000)
    assert ExternalToolConfigCache.size() == 0

    # Subsequent call must rebuild rather than hitting an already-expired snapshot.
    assert {:ok, %{v: :fresh_after_slow}} =
             ExternalToolConfigCache.get_or_build(
               "agt_slow",
               "router",
               control,
               fn -> {:ok, Map.put(control, :v, :fresh_after_slow), true} end,
               ttl_ms: 3_000
             )
  end

  test "max_in_flight caps active, stale, and ttl_ms: 0 uncached builds" do
    SystemsRuntime.put_env(:salix_agent, :external_tool_config_cache_max_in_flight, 2)

    control = %{tenant_id: "t_cap", group_id: "g_cap", purpose: nil}
    test_pid = SystemsRuntime.Proc.self()

    start_blocking = fn agent_id ->
      SystemsRuntime.TaskSupervisor.async_nolink(SalixAgent.TaskSup, fn ->
        ExternalToolConfigCache.get_or_build(agent_id, "router", control, fn ->
          SystemsRuntime.Proc.send(test_pid, {:cap_started, agent_id, SystemsRuntime.Proc.self()})

          SystemsRuntime.Proc.receive do
            :finish -> {:ok, Map.put(control, :agent, agent_id), true}
          end
        end)
      end)
    end

    t1 = start_blocking.("agt_cap_1")

    pid1 =
      SystemsRuntime.Proc.receive do
        {:cap_started, "agt_cap_1", pid} -> pid
      end

    t2 = start_blocking.("agt_cap_2")

    pid2 =
      SystemsRuntime.Proc.receive do
        {:cap_started, "agt_cap_2", pid} -> pid
      end

    # 3rd distinct cached key and ttl_ms: 0 uncached call are both rejected immediately.
    assert {:error, :external_tool_config_overloaded} =
             ExternalToolConfigCache.get_or_build("agt_cap_3", "router", control, fn ->
               {:ok, Map.put(control, :agent, "agt_cap_3"), true}
             end)

    assert {:error, :external_tool_config_overloaded} =
             ExternalToolConfigCache.get_or_build(
               "agt_cap_zero",
               "router",
               control,
               fn -> {:ok, Map.put(control, :agent, "agt_cap_zero"), true} end,
               ttl_ms: 0
             )

    # Moving an active flight to stale_flights still counts toward max_in_flight.
    assert :ok = ExternalToolConfigCache.discard("agt_cap_1")

    assert {:error, :external_tool_config_overloaded} =
             ExternalToolConfigCache.get_or_build("agt_cap_3", "router", control, fn ->
               {:ok, Map.put(control, :agent, "agt_cap_3"), true}
             end)

    # Release the two flights; capacity frees up.
    SystemsRuntime.Proc.send(pid1, :finish)
    SystemsRuntime.Proc.send(pid2, :finish)
    assert {:ok, {:ok, %{agent: "agt_cap_1"}}} = SystemsClock.yield(t1, 5_000)
    assert {:ok, {:ok, %{agent: "agt_cap_2"}}} = SystemsClock.yield(t2, 5_000)

    size_before_zero = ExternalToolConfigCache.size()

    assert {:ok, %{agent: "agt_cap_zero"}} =
             ExternalToolConfigCache.get_or_build(
               "agt_cap_zero",
               "router",
               control,
               fn -> {:ok, Map.put(control, :agent, "agt_cap_zero"), true} end,
               ttl_ms: 0
             )

    # ttl_ms: 0 never publishes to ETS.
    assert ExternalToolConfigCache.size() == size_before_zero
  end

  test "cache crash under :rest_for_one fails waiters without fan-out, kills orphan build, and recovers" do
    SystemsClock.manual(drive: true)
    on_exit(&SystemsClock.reset/0)

    control = %{tenant_id: "t_crash", group_id: "g_crash", purpose: nil}
    builds = :counters.new(1, [])
    test_pid = SystemsRuntime.Proc.self()

    build_fn = fn ->
      :counters.add(builds, 1, 1)
      SystemsRuntime.Proc.send(test_pid, {:crash_build_started, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :never -> {:ok, control, true}
      end
    end

    waiter_tasks =
      for _ <- 1..5 do
        SystemsRuntime.TaskSupervisor.async_nolink(SalixAgent.TaskSup, fn ->
          ExternalToolConfigCache.get_or_build("agt_crash_multi", "router", control, build_fn)
        end)
      end

    builder_pid =
      SystemsRuntime.Proc.receive do
        {:crash_build_started, pid} -> pid
      end

    refute_received {:crash_build_started, _}

    cache_pid = SystemsRuntime.Proc.whereis(ExternalToolConfigCache)
    old_task_sup = SystemsRuntime.Proc.whereis(SalixAgent.ExternalToolConfigCache.TaskSup)
    assert is_pid(cache_pid)
    assert is_pid(old_task_sup)

    builder_mon = SystemsRuntime.Proc.monitor(builder_pid)
    sup_mon = SystemsRuntime.Proc.monitor(old_task_sup)

    # Settle under the manual clock so all 5 waiters have entered in_flight on this
    # cache_pid before killing it; otherwise a late waiter can hit the restarted cache
    # and start a second blocking build.
    SystemsClock.settle()

    assert %{{"agt_crash_multi", "router"} => %{waiters: waiters}} =
             :sys.get_state(cache_pid).in_flight

    assert length(waiters) == 5

    Process.exit(cache_pid, :kill)

    # All 5 waiters fail fast with :external_tool_config_unavailable and ZERO fan-out amplification.
    results =
      Enum.map(waiter_tasks, fn task ->
        {:ok, res} = SystemsClock.yield(task, 5_000)
        res
      end)

    assert Enum.all?(results, &(&1 == {:error, :external_tool_config_unavailable}))
    assert :counters.get(builds, 1) == 1

    # :rest_for_one terminates the dedicated TaskSup and kills the orphan builder task.
    SystemsRuntime.Proc.receive do
      {:DOWN, ^sup_mon, :process, ^old_task_sup, _reason} -> :ok
    end

    SystemsRuntime.Proc.receive do
      {:DOWN, ^builder_mon, :process, ^builder_pid, _reason} -> :ok
    end

    # Synchronously confirm both supervised children are back up.
    children = Supervisor.which_children(SalixAgent.ExternalToolConfigCache.Supervisor)
    assert length(children) == 2
    assert Enum.all?(children, fn {_id, pid, _type, _mods} -> is_pid(pid) end)

    # Next request succeeds cleanly with total build count = 2.
    assert {:ok, %{recovered: true}} =
             ExternalToolConfigCache.get_or_build("agt_crash_multi", "router", control, fn ->
               :counters.add(builds, 1, 1)
               {:ok, Map.put(control, :recovered, true), true}
             end)

    assert :counters.get(builds, 1) == 2
  end

  test "origin-bearing Worker discovers IM exactly once on cold, warm, and degraded paths", %{
    worker: worker
  } do
    im_counter = :counters.new(1, [])
    mcp_counter = :counters.new(1, [])
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, CountingImProvider)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, CountingMcpProvider)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_counter, im_counter)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_counter, mcp_counter)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_im_mode, :ok)
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_mode, :ok)

    worker_id = worker["agent_id"]

    origin_ctx = %{
      source_message_ids: ["src_worker_1"],
      trusted_origins: [
        %{
          "provider" => "internal",
          "source_message_id" => "src_worker_1",
          "delegated_op" => "post_message"
        }
      ]
    }

    # 1. Cold build: IM discovered once, MCP discovered once.
    assert {:ok, cold_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", origin_ctx)

    assert "im_api.slack.post_message" in tool_names(cold_cfg)
    assert :counters.get(im_counter, 1) == 1
    assert :counters.get(mcp_counter, 1) == 1

    # 2. Warm hit: IM discovered once (live with origins), MCP reused from cache (0 new calls).
    assert {:ok, warm_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", origin_ctx)

    assert "im_api.slack.post_message" in tool_names(warm_cfg)
    assert :counters.get(im_counter, 1) == 2
    assert :counters.get(mcp_counter, 1) == 1

    # 3. Degraded MCP path (uncacheable): IM still discovered only once (not twice).
    ExternalToolConfigCache.clear()
    SystemsRuntime.put_env(:salix_agent, :ext_cache_test_mcp_mode, :unavailable)

    assert {:ok, degraded_cfg} =
             ExternalToolCall.runtime_session_config(worker_id, "worker", origin_ctx)

    assert "im_api.slack.post_message" in tool_names(degraded_cfg)
    assert :counters.get(im_counter, 1) == 3
    assert :counters.get(mcp_counter, 1) == 2
  end
end
