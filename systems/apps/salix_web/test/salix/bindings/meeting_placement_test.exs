defmodule Salix.Bindings.MeetingPlacementTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixMeet", "Elixir.SalixEnv"]

  alias SalixMeet.{CommaProvider, JoinDispatch, Store}
  alias SalixStore.{AgentVMM, Compute, Ids, Keys, Repo, S3}

  defmodule Chat do
    def post(_group, _conversation, _agent, key, _text), do: {:ok, %{"message_id" => key}}
  end

  defmodule FeishuDelivery do
    def post_text(_connect, _target, _text, _mentions, key), do: {:ok, %{"operation_ref" => key}}
  end

  defmodule Connector do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def init(opts) do
      :ok = SalixEnv.Bridge.register_owner(opts[:transport])
      {:ok, Map.new(opts)}
    end

    def handle_info({:env_rpc, ref, caller, message}, state) do
      send(state.test, {:connected_request, state.device, message})

      result =
        if message["method"] == "meeting_session_status",
          do: {:ok, %{"status" => "unavailable"}},
          else: state.result

      send(caller, {:env_rpc_reply, ref, result})
      {:noreply, state}
    end
  end

  defmodule HTTPRuntime do
    def init(test), do: test

    def call(conn, test) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:http_join, Jason.decode!(body)})
      Plug.Conn.send_resp(conn, 503, "response unavailable")
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    stop_meetings()

    envs = [
      {:salix_store, :s3_backend, S3.Fake},
      {:salix_meet, :runtime_driver, SalixMeet.RuntimeDriver.Connector},
      {:salix_meet, :meeting_dispatch_mod, Salix.Bindings.MeetingConnectDispatch},
      {:salix_meet, :agent_runtime_mod, SalixMeet.TestAgentRuntime},
      {:salix_meet, :comma_chat_mod, Chat},
      {:salix_web, :meeting_native_runtime_opts,
       [session_module: SalixMeetNative.FakeSession, session: [test_pid: self()]]},
      {:salix_store, :compute_workload_credential_secret, String.duplicate("m", 40)}
    ]

    previous =
      Enum.map(envs, fn {app, key, value} ->
        old = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end)

    if is_nil(Process.whereis(S3.Fake)), do: start_supervised!(S3.Fake)
    S3.Fake.reset()

    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM agent_vmm_registration_observations;
      DELETE FROM agent_vmm_sessions;
      DELETE FROM agent_vmm_registrations;
      DELETE FROM coding_sandbox_attachments;
      DELETE FROM compute_commands;
      DELETE FROM compute_grants;
      DELETE FROM compute_runtime_inputs;
      DELETE FROM compute_runtime_instances;
      DELETE FROM external_worker_bindings;
      DELETE FROM external_worker_operations;
      DELETE FROM service_routes;
      DELETE FROM service_exports;
      DELETE FROM service_imports;
      DELETE FROM compute_workloads;
      DELETE FROM compute_allocations;
      DELETE FROM compute_provider_bindings;
      DELETE FROM compute_environments;
      DELETE FROM compute_pools;
    END $$;
    """)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    {:ok, _} =
      S3.put(
        Keys.ctl_group(group),
        Jason.encode!(%{
          "tenant_id" => tenant,
          "group_id" => group,
          "name" => "Meeting placement"
        }),
        if_none_match: "*"
      )

    source = %{
      "tenant_id" => tenant,
      "group_id" => group,
      "conversation_id" => Ids.new_conversation_id(),
      "message_id" => "message-1",
      "user_id" => "usr_sender",
      "agent_id" => Ids.new_agent_id(group),
      "language" => "en",
      "text" => "join https://meet.google.com/abc-defg-hij"
    }

    on_exit(fn ->
      Enum.each(SalixMeetNative.list(), &SalixMeetNative.leave/1)
      stop_meetings()
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(previous, fn
        {app, key, {:ok, value}} -> SystemsRuntime.put_env(app, key, value)
        {app, key, :error} -> SystemsRuntime.delete_env(app, key)
      end)
    end)

    %{source: source, tenant: tenant, group: group}
  end

  test "automatic placement uses native_runtime directly even when VMM and connected meeting stations are ready",
       ctx do
    vmm!(ctx)
    {:ok, station} = Compute.ensure_group_station(ctx.tenant, ctx.group)
    device = "dev-station-" <> station.id
    connected!(ctx, {:ok, %{"accepted" => true}}, device)
    connected!(ctx, {:ok, %{"accepted" => true}})
    started_at = SystemsClock.monotonic_time(:millisecond)

    assert {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(ctx.source, %{})
    assert SystemsClock.monotonic_time(:millisecond) - started_at < 5_000
    settle_receive({:fake_session, _session, _opts})
    refute_received {:connected_request, _, _}

    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["runtime_source"] == "native_runtime"
    assert state["runtime_target"] == %{"source" => "native_runtime"}

    assert :ok = SalixMeet.Runtime.send_chat(meeting_id, "hello", "chat-1")
    assert_received {:fake_call, {:send_chat, "hello", "chat-1"}}
    refute_received {:connected_request, _, _}
  end

  test "automatic placement does not wait for a disconnected VMM Station", ctx do
    vmm!(ctx)
    started_at = SystemsClock.monotonic_time(:millisecond)

    assert {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(ctx.source, %{})
    assert SystemsClock.monotonic_time(:millisecond) - started_at < 5_000
    settle_receive({:fake_session, _session, _opts})
    refute_received {:connected_request, _, _}

    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["runtime_source"] == "native_runtime"
    assert state["runtime_target"] == %{"source" => "native_runtime"}
  end

  test "an explicit connected target that rejects the join falls back to the native runtime",
       ctx do
    connected!(ctx, {:ok, %{"accepted" => false, "error" => "runtime unavailable"}})
    meeting_id = create_connected_meeting!(ctx, "meeting-device")

    assert {:ok, _} = JoinDispatch.run(meeting_id)
    assert_received {:connected_request, "meeting-device", %{"method" => "meeting_join"}}
    assert_received {:fake_session, _session, _opts}
    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["runtime_source"] == "native_runtime"

    assert [%{"source" => "connected_runtime", "device_id" => "meeting-device"}] =
             state["join_dispatch"]["runtime_rejections"]
  end

  test "a connected timeout pins the selected device and never starts a native bot", ctx do
    connected!(ctx, {:error, :timeout})
    meeting_id = create_connected_meeting!(ctx, "meeting-device")

    assert {:error, {:join_failed, _}} = JoinDispatch.run(meeting_id)
    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["runtime_target"]["source"] == "connected_runtime"
    assert {:error, :join_liveness_unavailable} = JoinDispatch.run(meeting_id)
    assert_received {:connected_request, "meeting-device", %{"method" => "meeting_join"}}

    assert_received {:connected_request, "meeting-device",
                     %{"method" => "meeting_session_status"}}

    refute_received {:fake_session, _, _}
  end

  test "a provider denial stays on the connected runtime", ctx do
    connected!(ctx, {:ok, %{"accepted" => false, "reason_code" => "admission_denied"}})
    meeting_id = create_connected_meeting!(ctx, "meeting-device")

    assert {:error, {:join_failed, _}} = JoinDispatch.run(meeting_id)
    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["runtime_source"] == "connected_runtime"
    assert state["status"] == "failed"
    assert state["reason_code"] == "admission_denied"
    refute_received {:fake_session, _, _}
  end

  test "already_in_meeting from a connected runtime abandons without starting a native bot",
       ctx do
    connected!(
      ctx,
      {:ok,
       %{
         "accepted" => false,
         "reason_code" => "already_in_meeting",
         "existing_meeting_id" => "mtg-cal-existing"
       }}
    )

    meeting_id = create_connected_meeting!(ctx, "meeting-device")

    assert {:error, {:join_abandoned, {:already_in_meeting, "mtg-cal-existing"}}} =
             JoinDispatch.run(meeting_id)

    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["join_dispatch"]["status"] == "abandoned"
    refute_received {:fake_session, _, _}
  end

  test "an explicit HTTP runtime error does not prove that it accepted no join", ctx do
    base = SalixIM.TestSupport.BanditServer.serve_plug!(HTTPRuntime, self())
    override(:salix_meet, :runtime_driver, SalixMeet.RuntimeDriver.HTTP)
    override(:salix_meet, :runtime_base_url, base)
    assert SalixMeet.MeetingRuntimePolicy.default_source() == "connected_runtime"
    override(:salix_meet, :http_runtime_source, "native_runtime")
    assert {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(ctx.source, %{})
    settle_receive({:http_join, payload})
    assert payload["meeting_id"] == meeting_id
    assert payload["runtime_source"] == "native_runtime"
    assert payload["runtime_policy"] == %{"source" => "native_runtime", "join_as" => "guest"}

    assert settle_until(fn ->
             case Store.get(meeting_id) do
               {:ok, %{"state" => %{"status" => "failed"}}, _} -> true
               _ -> false
             end
           end)

    assert {:error, :terminal_meeting} = JoinDispatch.run(payload["meeting_id"])
    refute_received {:http_join, _}
    refute_received {:fake_session, _, _}
  end

  test "a stale claim cannot replace the durable runtime target", ctx do
    meeting_id = "meeting-fence"

    {:ok, _, _} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group,
          "runtime_source" => "automatic"
        }
      )

    {:ok, :claimed, _, _, _} =
      Store.claim_join_dispatch(meeting_id, %{"generation" => "current", "claimed_by" => "test"})

    target = %{"source" => "native_runtime"}
    S3.Fake.set_fault({:pause, :get, Keys.meet_state(meeting_id)})

    selection =
      SystemsRuntime.Task.async(fn ->
        Store.select_join_runtime(meeting_id, "current", target)
      end)

    assert settle_until(&S3.Fake.paused?/0)

    assert {:ok, _, _} =
             Store.update_state_retrying(meeting_id, &Map.put(&1, "title", "Concurrent update"))

    S3.Fake.release_pause()
    assert {:ok, _, _} = settled_await(selection)

    assert {:error, :fenced} =
             Store.select_join_runtime(meeting_id, "stale", %{"source" => "connected_runtime"})

    assert {:ok, %{"state" => %{"runtime_target" => ^target}}, _} = Store.get(meeting_id)
  end

  defp vmm!(ctx) do
    {:ok, registration} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: "placement-host",
        tenant_id: ctx.tenant,
        group_id: ctx.group,
        device_id: "host-device",
        credential: String.duplicate("e", 32),
        desired_enabled: true
      })

    Repo.update_all(AgentVMM.Registration, set: [status: "ready"])

    {:ok, pool} =
      Compute.create_pool(%{
        id: "placement-pool",
        tenant_id: ctx.tenant,
        name: "Meeting",
        region: "local",
        provider_policy: %{"providers" => ["agent_vmm"]},
        capabilities: ["runtime_exec", "runtime_process"]
      })

    {:ok, environment} =
      Compute.create_environment(%{
        id: "placement-env",
        tenant_id: ctx.tenant,
        owner_type: "project",
        owner_id: "placement-project",
        pool_id: pool.id
      })

    {:ok, binding} =
      Compute.create_provider_binding(%{
        id: "placement-binding",
        pool_id: pool.id,
        environment_id: environment.id,
        provider: "agent_vmm",
        provider_ref: registration.id,
        generation: 1
      })

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway", %{
               "connectionEpoch" => "1",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    %{registration: registration, environment: environment, binding: binding}
  end

  defp create_connected_meeting!(ctx, device) do
    meeting_id = "mtg-connected-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    agent_id = Ids.new_agent_id(ctx.group)
    session_id = Ids.new_session_id()

    {:ok, _doc, _etag} =
      Store.create_once(meeting_id,
        state: %{
          "meeting_id" => meeting_id,
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group,
          "meeting_agent_id" => agent_id,
          "meeting_session_id" => session_id,
          "provider" => "comma",
          "meet_url" => "https://meet.google.com/abc-defg-hij",
          "runtime_token" => "tok-connected",
          "runtime_source" => "connected_runtime",
          "runtime_target" => %{
            "source" => "connected_runtime",
            "device_id" => device,
            "connect_id" => device <> "-connect"
          }
        }
      )

    meeting_id
  end

  defp connected!(ctx, result, device \\ "meeting-device") do
    {:ok, transport, _record} =
      SalixEnv.Registry.connect(to_string(node()), %{
        "tenant_id" => ctx.tenant,
        "group_id" => ctx.group,
        "device_id" => device,
        "connector_id" => device <> "-connector",
        "connect_id" => device <> "-connect",
        "capabilities" => %{"meeting_runtime" => true}
      })

    start_supervised!(
      Supervisor.child_spec(
        {Connector, transport: transport, test: self(), result: result, device: device},
        id: device
      )
    )
  end

  defp stop_meetings do
    if Process.whereis(SalixMeet.MeetingSup) do
      for {_, pid, _, _} <- DynamicSupervisor.which_children(SalixMeet.MeetingSup),
          is_pid(pid),
          do: DynamicSupervisor.terminate_child(SalixMeet.MeetingSup, pid)
    end
  end

  defp override(app, key, value) do
    previous = SystemsRuntime.fetch_env(app, key)
    SystemsRuntime.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> SystemsRuntime.put_env(app, key, old)
        :error -> SystemsRuntime.delete_env(app, key)
      end
    end)
  end
end
