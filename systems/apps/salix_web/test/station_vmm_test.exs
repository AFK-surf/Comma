defmodule SalixWeb.StationVMMTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias SalixEnv.Bridge
  alias SalixEnv.Protocol
  alias SalixStore.AgentVMM.Registration
  alias SalixStore.Repo
  alias SalixStore.StationVMMLease
  alias SalixWeb.ConnectorSocket
  alias SalixWeb.StationVMM

  @valid_station_id String.duplicate("ab", 32)
  @valid_sha256 String.duplicate("cd", 32)

  defmodule FakeBridge do
    def rpc(env_id, envelope, timeout) do
      if test_pid = Process.get(:station_vmm_test_pid) do
        send(test_pid, {:bridge_rpc, env_id, envelope, timeout})
      end

      {:ok, %{"ok" => true, "method" => envelope["method"], "env_id" => env_id}}
    end
  end

  defmodule StubOwner do
    use SystemsRuntime.Server

    def start_link(opts \\ []), do: SystemsRuntime.Server.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      if env_id = Keyword.get(opts, :env_id) do
        :ok = Bridge.register_owner(env_id)
      end

      {:ok, %{env_id: Keyword.get(opts, :env_id), superseded: []}}
    end

    @impl true
    def handle_call(:superseded, _from, state), do: {:reply, state.superseded, state}

    @impl true
    def handle_info({:station_vmm_superseded, reg_id, _new_owner}, state) do
      {:noreply, %{state | superseded: [reg_id | state.superseded]}}
    end

    def handle_info({:env_rpc, ref, from, envelope}, state) do
      send(
        from,
        {:env_rpc_reply, ref,
         {:ok,
          %{
            "ok" => true,
            "via" => "real_bridge",
            "method" => envelope["method"],
            "id" => envelope["id"],
            "params" => envelope["params"]
          }}}
      )

      {:noreply, state}
    end

    def handle_info({:env_vmm_stream_open, ref, from, _relay, envelope}, state) do
      send(
        from,
        {:env_rpc_reply, ref,
         {:ok,
          %{
            "ok" => true,
            "stream_id" => envelope["id"],
            "initial_credit" => 4096
          }}}
      )

      {:noreply, state}
    end

    def handle_info(_other, state), do: {:noreply, state}
  end

  defp unique_reg_id(prefix) do
    "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
  end

  defp insert_registration!(reg_id, overrides \\ %{}) do
    now = SystemsClock.utc_now()

    attrs =
      Map.merge(
        %{
          id: reg_id,
          tenant_id: "tenant-1",
          group_id: "group-1",
          device_id: "dev-#{reg_id}",
          status: "ready",
          revision: 1,
          policy_revision: 1,
          desired_enabled: true,
          authorization_expires_at: DateTime.add(now, 86_400, :second),
          next_controller_sequence: 1,
          connected: false,
          created_at: now,
          updated_at: now
        },
        overrides
      )

    Repo.insert!(struct(Registration, attrs))
  end

  defp start_isolated_registry do
    id = SystemsRuntime.Proc.unique_integer([:positive])
    name = :"station_vmm_test_#{id}"
    {:ok, _pid} = start_supervised({StationVMM, name: name})
    name
  end

  defp base_socket_state(overrides \\ %{}) do
    Map.merge(
      %ConnectorSocket.State{
        env_id: "env-test-1",
        connector_run_id: "run-test-1",
        tenant_id: "tenant-1",
        group_id: "group-1",
        device_id: @valid_station_id,
        scope: "full",
        device_read_only: false,
        relay: %{station_id: @valid_station_id},
        vmm_registrations: %{},
        vmm_streams: %{}
      },
      overrides
    )
  end

  test "PG lease ownership enforces monotonic epochs, cross-generation fencing, renewal, expiry, and reaping" do
    reg = start_isolated_registry()
    reg_id = unique_reg_id("reg")
    insert_registration!(reg_id)

    assert StationVMM.valid_station_id?(@valid_station_id)
    refute StationVMM.valid_station_id?("too-short")
    refute StationVMM.valid_station_id?(String.duplicate("zz", 32))

    # Unknown or revoked registrations fail closed.
    assert {:error, :registration_not_found} =
             StationVMM.register_host(
               "missing-reg",
               %{
                 station_id: @valid_station_id,
                 env_id: "env-0",
                 tenant_id: "tenant-1",
                 group_id: "group-1",
                 owner_pid: self()
               },
               reg
             )

    revoked_id = unique_reg_id("revoked")
    insert_registration!(revoked_id, %{status: "revoked"})

    assert {:error, :registration_revoked} =
             StationVMM.register_host(
               revoked_id,
               %{
                 station_id: @valid_station_id,
                 env_id: "env-0",
                 tenant_id: "tenant-1",
                 group_id: "group-1",
                 owner_pid: self()
               },
               reg
             )

    # Tenant mismatch and group mismatch both fail closed.
    assert {:error, :tenant_mismatch} =
             StationVMM.register_host(
               reg_id,
               %{
                 station_id: @valid_station_id,
                 env_id: "env-0",
                 tenant_id: "other-tenant",
                 group_id: "group-1",
                 owner_pid: self()
               },
               reg
             )

    assert {:error, :group_mismatch} =
             StationVMM.register_host(
               reg_id,
               %{
                 station_id: @valid_station_id,
                 env_id: "env-0",
                 tenant_id: "tenant-1",
                 group_id: "other-group",
                 owner_pid: self()
               },
               reg
             )

    assert :legacy_worker == StationVMM.active_transport(reg_id)

    {:ok, owner1} = StubOwner.start_link()

    {:ok, entry1} =
      StationVMM.register_host(
        reg_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-1",
          tenant_id: "tenant-1",
          group_id: "group-1",
          owner_pid: owner1,
          lease_ttl_ms: 10_000
        },
        reg
      )

    assert entry1.registration_id == reg_id
    assert entry1.epoch == 1
    assert entry1.owner_node == to_string(node())
    assert {:connector_socket, %{epoch: 1, env_id: "env-1"}} = StationVMM.active_transport(reg_id)

    # Atomic takeover by owner2 increments epoch to 2 and notifies owner1.
    {:ok, owner2} = StubOwner.start_link()

    {:ok, entry2} =
      StationVMM.register_host(
        reg_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-2",
          tenant_id: "tenant-1",
          group_id: "group-1",
          owner_pid: owner2,
          lease_ttl_ms: 10_000
        },
        reg
      )

    assert entry2.epoch == 2
    assert entry2.owner_pid == owner2
    assert {:connector_socket, %{epoch: 2, env_id: "env-2"}} = StationVMM.active_transport(reg_id)
    assert [^reg_id] = SystemsRuntime.Server.call(owner1, :superseded)

    # Stale epoch 1 renew & unregister MUST NOT affect epoch 2.
    assert {:error, :stale_epoch} = StationVMM.renew_host(reg_id, 1)
    assert :ok == StationVMM.unregister_host(reg_id, 1, reg)
    assert :ok == StationVMM.unregister_host(reg_id, owner1, reg)
    assert {:connector_socket, %{epoch: 2, env_id: "env-2"}} = StationVMM.active_transport(reg_id)

    # Current epoch 2 renew succeeds and extends lease_expires_at.
    later = DateTime.add(SystemsClock.utc_now(), 5, :second)
    assert {:ok, extended} = StationVMM.renew_host(reg_id, 2, now: later, lease_ttl_ms: 15_000)
    assert DateTime.compare(extended, entry2.lease_expires_at) == :gt

    # Lease expiry hides the lease from lookup/active_transport and reap clears it while keeping epoch=2.
    past_expiry = DateTime.add(extended, 1, :second)
    assert :error == StationVMM.lookup(reg_id, now: past_expiry)
    assert :legacy_worker == StationVMM.active_transport(reg_id, now: past_expiry)
    assert {:ok, reaped} = StationVMMLease.reap_expired_leases(64, now: past_expiry)
    assert reaped >= 1
    assert :legacy_worker == StationVMM.active_transport(reg_id)

    # Re-registering after reap advances epoch monotonically to 3 (never resets to 1).
    {:ok, entry3} =
      StationVMM.register_host(
        reg_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-3",
          tenant_id: "tenant-1",
          group_id: "group-1",
          owner_pid: owner2
        },
        reg
      )

    assert entry3.epoch == 3

    # Stopping owner2 releases epoch 3 asynchronously via :DOWN monitor (0 sleep deterministic sync).
    :ok = SystemsRuntime.Server.stop(owner2)
    :ok = SystemsRuntime.Server.stop(owner1)
    assert :ok == StationVMM.await_pending_releases(reg)
    assert :legacy_worker == StationVMM.active_transport(reg_id)
  end

  test "ConnectorSocket handles vmm.register / vmm.unregister, enforces scope & station_id, and drops stale epochs on heartbeat" do
    reg_id = unique_reg_id("sock-reg")
    insert_registration!(reg_id)
    state = base_socket_state()

    # Read-only scope and managed_compute are both forbidden.
    ro_state = base_socket_state(%{scope: "local_file_read"})

    req =
      Protocol.encode(%{
        "id" => "r1",
        "type" => "request",
        "method" => "vmm.register",
        "params" => %{"registration_id" => reg_id}
      })

    assert {:push, {:text, raw_ro}, _} = ConnectorSocket.handle_in({req, opcode: :text}, ro_state)

    assert %{"id" => "r1", "type" => "error", "error" => "vmm_scope_forbidden"} =
             Jason.decode!(raw_ro)

    mc_state = base_socket_state(%{managed_compute: true})
    assert {:push, {:text, raw_mc}, _} = ConnectorSocket.handle_in({req, opcode: :text}, mc_state)

    assert %{"id" => "r1", "type" => "error", "error" => "vmm_scope_forbidden"} =
             Jason.decode!(raw_mc)

    # Cross-group socket is rejected.
    other_group_state = base_socket_state(%{group_id: "other-group"})

    assert {:push, {:text, raw_grp}, _} =
             ConnectorSocket.handle_in({req, opcode: :text}, other_group_state)

    assert %{"id" => "r1", "type" => "error", "error" => "group_mismatch"} =
             Jason.decode!(raw_grp)

    # Invalid station identity is rejected.
    bad_id_state = base_socket_state(%{device_id: "not-hex", relay: nil})

    assert {:push, {:text, raw_bad}, _} =
             ConnectorSocket.handle_in({req, opcode: :text}, bad_id_state)

    assert %{"id" => "r1", "type" => "error", "error" => "station_identity_required"} =
             Jason.decode!(raw_bad)

    # Valid registration succeeds and records registration_id => epoch.
    assert {:push, {:text, raw_ok}, state2} =
             ConnectorSocket.handle_in({req, opcode: :text}, state)

    decoded = Jason.decode!(raw_ok)
    assert decoded["type"] == "response"
    assert decoded["result"]["ok"] == true
    assert decoded["result"]["registration_id"] == reg_id
    assert decoded["result"]["epoch"] == 1
    assert is_binary(decoded["result"]["lease_expires_at"])
    assert decoded["result"]["transport"] == "connector_socket"
    assert Map.get(state2.vmm_registrations, reg_id) == 1
    assert {:ok, %{epoch: 1}} = StationVMM.lookup(reg_id)

    # Superseded notification clears vmm_registrations on old socket.
    assert {:ok, state_sup} =
             ConnectorSocket.handle_info({:station_vmm_superseded, reg_id, self()}, state2)

    refute Map.has_key?(state_sup.vmm_registrations, reg_id)

    # Takeover bumps epoch to 2 -> :heartbeat on old socket (holding epoch 1) evicts stale epoch.
    {:ok, %{epoch: 2}} =
      StationVMMLease.acquire_lease(reg_id, %{
        station_id: @valid_station_id,
        env_id: "env-takeover",
        tenant_id: "tenant-1",
        group_id: "group-1"
      })

    stale_hb_state = %{
      state2
      | last_peer_heartbeat_ms: SystemsClock.monotonic_time(:millisecond)
    }

    assert {:push, {:text, _hb}, state_after_hb} =
             ConnectorSocket.handle_info(:heartbeat, stale_hb_state)

    refute Map.has_key?(state_after_hb.vmm_registrations, reg_id)

    # Unregister of epoch 2 removes registration cleanly.
    unreg_req =
      Protocol.encode(%{
        "id" => "r2",
        "type" => "request",
        "method" => "vmm.unregister",
        "params" => %{"registration_id" => reg_id}
      })

    state_ep2 = %{state2 | vmm_registrations: %{reg_id => 2}}

    assert {:push, {:text, raw_unreg}, state3} =
             ConnectorSocket.handle_in({unreg_req, opcode: :text}, state_ep2)

    assert %{"id" => "r2", "type" => "response", "result" => %{"ok" => true}} =
             Jason.decode!(raw_unreg)

    refute Map.has_key?(state3.vmm_registrations, reg_id)
    assert :error == StationVMM.lookup(reg_id)
  end

  test "ConnectorSocket bidirectional VMM stream enforces send/recv credit windows and fails closed on overrun" do
    state = base_socket_state()
    stream_id = "vmm-stream-1"
    open_ref = make_ref()

    open_msg =
      Protocol.request(
        "vmm.stream_open",
        %{"registration_id" => "reg-stream", "kind" => "exec", "initial_credit" => 10},
        stream_id
      )

    # 1. Open stream pushes vmm.stream_open request and tracks pending stream.
    assert {:push, {:text, _encoded_open}, state1} =
             ConnectorSocket.handle_info(
               {:env_vmm_stream_open, open_ref, self(), self(), open_msg},
               state
             )

    assert Map.has_key?(state1.vmm_streams, stream_id)
    assert state1.vmm_streams[stream_id].recv_credit == 10
    assert state1.vmm_streams[stream_id].opened == false

    # 2. Station accepts stream with peer initial_credit = 8.
    open_reply =
      Protocol.encode(%{
        "id" => stream_id,
        "type" => "response",
        "result" => %{"ok" => true, "stream_id" => stream_id, "initial_credit" => 8}
      })

    assert {:ok, state2} = ConnectorSocket.handle_in({open_reply, opcode: :text}, state1)
    assert_received {:env_rpc_reply, ^open_ref, {:ok, %{"ok" => true, "initial_credit" => 8}}}
    assert state2.vmm_streams[stream_id].opened == true
    assert state2.vmm_streams[stream_id].send_credit == 8

    # 3. Cloud -> Station send within credit (5 bytes) succeeds; exceeding remaining (4 > 3) fails with :credit_exhausted.
    send_ref1 = make_ref()

    assert {:push, {:text, pushed_data}, state3} =
             ConnectorSocket.handle_info(
               {:env_vmm_stream_send, send_ref1, self(), self(), stream_id, "hello", false},
               state2
             )

    assert_received {:env_vmm_stream_reply, ^send_ref1, {:ok, 3}}

    assert %{"type" => "stream", "stream" => %{"channel" => "vmm", "seq" => 0}} =
             Jason.decode!(pushed_data)

    send_ref2 = make_ref()

    assert {:ok, state3_same} =
             ConnectorSocket.handle_info(
               {:env_vmm_stream_send, send_ref2, self(), self(), stream_id, "1234", false},
               state3
             )

    assert_received {:env_vmm_stream_reply, ^send_ref2, {:error, :credit_exhausted}}
    assert state3_same.vmm_streams[stream_id].send_credit == 3

    # 4. Station -> Cloud vmm_credit replenishes send_credit (+10 => 13) so 4-byte send now succeeds.
    credit_frame =
      Protocol.encode(%{
        "id" => stream_id,
        "type" => "stream",
        "stream" => %{"channel" => "vmm_credit", "credit" => 10}
      })

    assert {:ok, state4} = ConnectorSocket.handle_in({credit_frame, opcode: :text}, state3_same)
    assert_received {:vmm_stream_credit, ^stream_id, 10, 13}

    send_ref3 = make_ref()

    assert {:push, {:text, _}, state5} =
             ConnectorSocket.handle_info(
               {:env_vmm_stream_send, send_ref3, self(), self(), stream_id, "1234", false},
               state4
             )

    assert_received {:env_vmm_stream_reply, ^send_ref3, {:ok, 9}}

    # 5. Station -> Cloud data within recv_credit (6 <= 10) delivers normalized "bytes"; Cloud grants +4 credit (recv_credit => 8).
    in_frame =
      Protocol.encode(%{
        "id" => stream_id,
        "type" => "stream",
        "stream" => %{"channel" => "vmm", "data" => Base.encode64("abcdef"), "seq" => 0}
      })

    assert {:ok, state6} = ConnectorSocket.handle_in({in_frame, opcode: :text}, state5)

    assert_received {:vmm_stream_frame, ^stream_id,
                     %{"channel" => "vmm", "bytes" => "abcdef", "eof" => false, "seq" => 0}}

    assert state6.vmm_streams[stream_id].recv_credit == 4

    grant_ref = make_ref()

    assert {:push, {:text, grant_push}, state7} =
             ConnectorSocket.handle_info(
               {:env_vmm_stream_grant_credit, grant_ref, self(), self(), stream_id, 4},
               state6
             )

    assert_received {:env_vmm_stream_reply, ^grant_ref, {:ok, 8}}

    assert %{"type" => "stream", "stream" => %{"channel" => "vmm_credit", "credit" => 4}} =
             Jason.decode!(grant_push)

    # 5b. Half-close: peer sends eof: true -> stream stays open for Cloud outbound data & peer vmm_credit.
    peer_eof =
      Protocol.encode(%{
        "id" => stream_id,
        "type" => "stream",
        "stream" => %{
          "channel" => "vmm",
          "data" => Base.encode64("xy"),
          "eof" => true,
          "seq" => 1
        }
      })

    assert {:ok, state7b} = ConnectorSocket.handle_in({peer_eof, opcode: :text}, state7)

    assert_received {:vmm_stream_frame, ^stream_id,
                     %{"channel" => "vmm", "bytes" => "xy", "eof" => true, "seq" => 1}}

    assert state7b.vmm_streams[stream_id].peer_eof == true
    assert state7b.vmm_streams[stream_id].local_eof == false

    send_after_peer_eof = make_ref()

    assert {:push, {:text, _}, state7c} =
             ConnectorSocket.handle_info(
               {:env_vmm_stream_send, send_after_peer_eof, self(), self(), stream_id, "ok",
                false},
               state7b
             )

    assert_received {:env_vmm_stream_reply, ^send_after_peer_eof, {:ok, 7}}

    # Receiving another peer frame after peer_eof fails closed with vmm_peer_eof_violation.
    dup_peer_frame =
      Protocol.encode(%{
        "id" => stream_id,
        "type" => "stream",
        "stream" => %{"channel" => "vmm", "data" => Base.encode64("z"), "seq" => 2}
      })

    assert {:push, {:text, eof_err}, state8} =
             ConnectorSocket.handle_in({dup_peer_frame, opcode: :text}, state7c)

    assert_received {:vmm_stream_closed, ^stream_id, :protocol_error}

    assert %{
             "type" => "stream",
             "error" => "vmm_peer_eof_violation",
             "stream" => %{"channel" => "vmm", "eof" => true}
           } = Jason.decode!(eof_err)

    refute Map.has_key?(state8.vmm_streams, stream_id)

    # 6. Separate stream tests credit overrun and external JSON "bytes" rejection.
    stream_id2 = "vmm-stream-overrun"
    open_ref2 = make_ref()

    open_msg2 =
      Protocol.request(
        "vmm.stream_open",
        %{"registration_id" => "reg-stream", "kind" => "exec", "initial_credit" => 4},
        stream_id2
      )

    assert {:push, {:text, _}, st_a} =
             ConnectorSocket.handle_info(
               {:env_vmm_stream_open, open_ref2, self(), self(), open_msg2},
               state8
             )

    open_reply2 =
      Protocol.encode(%{
        "id" => stream_id2,
        "type" => "response",
        "result" => %{"ok" => true, "stream_id" => stream_id2, "initial_credit" => 8}
      })

    assert {:ok, st_b} = ConnectorSocket.handle_in({open_reply2, opcode: :text}, st_a)
    assert_received {:env_rpc_reply, ^open_ref2, {:ok, _}}

    overrun_frame =
      Protocol.encode(%{
        "id" => stream_id2,
        "type" => "stream",
        "stream" => %{"channel" => "vmm", "data" => Base.encode64("12345"), "seq" => 0}
      })

    assert {:push, {:text, overrun_err}, st_c} =
             ConnectorSocket.handle_in({overrun_frame, opcode: :text}, st_b)

    assert_received {:vmm_stream_closed, ^stream_id2, :credit_exceeded}

    assert %{
             "type" => "stream",
             "error" => "vmm_credit_exceeded",
             "stream" => %{"channel" => "vmm", "eof" => true}
           } = Jason.decode!(overrun_err)

    refute Map.has_key?(st_c.vmm_streams, stream_id2)
  end

  test "real SalixEnv.Bridge.rpc/3 round-trip succeeds without replacing Bridge" do
    reg = start_isolated_registry()
    reg_id = unique_reg_id("real-bridge-reg")
    env_id = unique_reg_id("real-bridge-env")
    insert_registration!(reg_id)

    {:ok, owner} = start_supervised({StubOwner, env_id: env_id})

    {:ok, _} =
      StationVMM.register_host(
        reg_id,
        %{
          station_id: @valid_station_id,
          env_id: env_id,
          tenant_id: "tenant-1",
          group_id: "group-1",
          owner_pid: owner
        },
        reg
      )

    assert {:ok,
            %{
              "ok" => true,
              "via" => "real_bridge",
              "method" => "vmm.exec",
              "id" => id,
              "params" => %{
                "registration_id" => ^reg_id,
                "command" => ["/bin/echo", "hello"]
              }
            }} =
             StationVMM.exec(reg_id, %{"command" => ["/bin/echo", "hello"]})

    assert is_binary(id) and String.starts_with?(id, "req_")

    # call_leased/6 executes zero SQL queries and overwrites spoofed registration_id.
    caller = self()
    handler = "station-vmm-call-leased-zero-sql"

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, _metadata, _ ->
        if self() == caller, do: send(caller, :unexpected_sql_query)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, %{"via" => "real_bridge", "params" => %{"registration_id" => ^reg_id}}} =
             StationVMM.call_leased(
               reg_id,
               env_id,
               to_string(node()),
               "vmm.exec",
               %{"command" => ["/bin/true"], "registration_id" => "spoofed"}
             )

    refute_received :unexpected_sql_query

    # open_stream_leased/7 also executes zero SQL queries and goes through real Bridge.open_vmm_stream/4.
    assert {:ok, %{owner: ^owner, send_credit: 4096, recv_credit: 2048}} =
             StationVMM.open_stream_leased(
               reg_id,
               env_id,
               to_string(node()),
               "exec",
               %{"command" => ["sh"]},
               self(),
               initial_credit: 2048
             )

    refute_received :unexpected_sql_query
  end

  test "control-plane RPC wrappers validate params, accept x-comma-archive-* headers, and align Protocol timeouts" do
    reg = start_isolated_registry()
    reg_id = unique_reg_id("rpc-reg")
    insert_registration!(reg_id)
    Process.put(:station_vmm_test_pid, self())

    {:ok, _} =
      StationVMM.register_host(
        reg_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-rpc-1",
          tenant_id: "tenant-1",
          group_id: "group-1",
          owner_pid: self()
        },
        reg
      )

    opts = [bridge: FakeBridge]

    # vmm.exec with command array & custom timeout_ms propagates timeout_ms + 20_000.
    assert {:error, :invalid_exec_command} = StationVMM.exec(reg_id, %{"command" => []}, opts)

    assert {:ok, %{"ok" => true}} =
             StationVMM.exec(
               reg_id,
               %{"command" => ["/bin/sh", "-c", "echo hi"], "timeout_ms" => 120_000},
               opts
             )

    assert_received {:bridge_rpc, "env-rpc-1",
                     %{
                       "type" => "request",
                       "method" => "vmm.exec",
                       "params" => %{"registration_id" => ^reg_id}
                     }, 140_000}

    # vmm.workspace requires op.
    assert {:error, :invalid_workspace_op} = StationVMM.workspace(reg_id, %{}, opts)

    assert {:ok, %{"ok" => true}} =
             StationVMM.workspace(reg_id, %{"op" => "list", "network" => "DENY_ALL"}, opts)

    assert_received {:bridge_rpc, "env-rpc-1",
                     %{"method" => "vmm.workspace", "params" => %{"op" => "list"}}, 95_000}

    # vmm.build_vm propagates 300s timeout.
    assert {:ok, %{"ok" => true}} = StationVMM.build_vm(reg_id, %{"image" => "alpine:3.20"}, opts)

    assert_received {:bridge_rpc, "env-rpc-1",
                     %{"method" => "vmm.build_vm", "params" => %{"image" => "alpine:3.20"}},
                     300_000}

    # vmm.image_import forbids inline blobs, accepts x-comma-archive-* headers, and propagates 760s timeout.
    assert {:error, :inline_image_blob_forbidden} =
             StationVMM.image_import(
               reg_id,
               %{
                 "url" => "https://cdn.example.com/a.tar",
                 "sha256" => @valid_sha256,
                 "data" => "abc"
               },
               opts
             )

    assert {:ok, %{"ok" => true}} =
             StationVMM.image_import(
               reg_id,
               %{
                 "x-comma-archive-url" => "https://cdn.example.com/img.tar.zst",
                 "x-comma-archive-sha256" => String.upcase(@valid_sha256)
               },
               opts
             )

    assert_received {:bridge_rpc, "env-rpc-1",
                     %{
                       "method" => "vmm.image_import",
                       "params" => %{
                         "url" => "https://cdn.example.com/img.tar.zst",
                         "sha256" => @valid_sha256
                       }
                     }, 760_000}

    # vmm.stream_close propagates 15s timeout.
    assert {:ok, %{"ok" => true}} = StationVMM.close_stream(reg_id, "s-1", "done", opts)

    assert_received {:bridge_rpc, "env-rpc-1",
                     %{
                       "method" => "vmm.stream_close",
                       "params" => %{"stream_id" => "s-1", "reason" => "done"}
                     }, 15_000}
  end

  test "ConnectorSocket.pending_rpc_timeout_ms/1 preserves non-VMM positive-int clamping and 0 fallback while relaxing VMM" do
    prev =
      SystemsRuntime.get_env(:salix_web, :connector_pending_rpc_absolute_timeout_ms, :__unset__)

    on_exit(fn ->
      if prev == :__unset__ do
        SystemsRuntime.delete_env(:salix_web, :connector_pending_rpc_absolute_timeout_ms)
      else
        SystemsRuntime.put_env(:salix_web, :connector_pending_rpc_absolute_timeout_ms, prev)
      end
    end)

    # Default (120_000): non-VMM long RPCs stay clamped to 120_000, VMM uses full protocol timeout.
    SystemsRuntime.delete_env(:salix_web, :connector_pending_rpc_absolute_timeout_ms)
    assert ConnectorSocket.pending_rpc_timeout_ms(%{"method" => "computer_use"}) == 120_000
    assert ConnectorSocket.pending_rpc_timeout_ms(%{"method" => "android"}) == 120_000
    assert ConnectorSocket.pending_rpc_timeout_ms(%{"method" => "vmm.image_import"}) == 760_000

    assert ConnectorSocket.pending_rpc_timeout_ms(%{
             "method" => "vmm.exec",
             "params" => %{"timeout_ms" => 200_000}
           }) == 220_000

    # Configured 0 (non-positive): non-VMM falls back to full protocol timeout (never clamped to 0).
    SystemsRuntime.put_env(:salix_web, :connector_pending_rpc_absolute_timeout_ms, 0)
    assert ConnectorSocket.pending_rpc_timeout_ms(%{"method" => "computer_use"}) == 600_000
    assert ConnectorSocket.pending_rpc_timeout_ms(%{"method" => "android"}) == 220_000
    assert ConnectorSocket.pending_rpc_timeout_ms(%{"method" => "vmm.image_import"}) == 760_000
  end

  test "ConnectorSocket vmm.register auto-registers missing rows idempotently and initializes shell workload" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "tenant-auto-#{uniq}"
    group_id = "group-auto-#{uniq}"
    user_id = "user-auto-#{uniq}"
    device_id = "dev-auto-#{uniq}"
    env_id = "env-auto-#{uniq}"

    {:ok, pool} = SalixStore.Compute.ensure_managed_default_pool(tenant_id, "agent_vmm")

    {:ok, _env} =
      SalixStore.Compute.ensure_environment(%{
        id: env_id,
        tenant_id: tenant_id,
        owner_type: "group",
        owner_id: group_id,
        pool_id: pool.id,
        retention: %{"mode" => "retain"}
      })

    state =
      base_socket_state(%{
        env_id: "sock-env-auto-#{uniq}",
        tenant_id: tenant_id,
        group_id: group_id,
        device_id: device_id,
        owner_user_id: user_id
      })

    # First vmm.register with NO pre-existing Registration row and omitted registration_id.
    req1 =
      Protocol.encode(%{
        "id" => "auto-1",
        "type" => "request",
        "method" => "vmm.register",
        "params" => %{
          "capabilities" => %{
            "methods" => [
              "vmm.exec",
              "vmm.container.create",
              "vmm.container.start",
              "vmm.container.list",
              "vmm.container.stop",
              "vmm.container.delete",
              "vmm.image.list",
              "vmm.image.import",
              "vmm.volume.create",
              "vmm.volume.list",
              "vmm.volume.delete",
              "vmm.process.start",
              "vmm.process.write",
              "vmm.process.tail",
              "vmm.process.stop",
              "vmm.workspace",
              "vmm.build_vm",
              "vmm.stream_open",
              "vmm.stream_close"
            ]
          }
        }
      })

    assert {:push, {:text, raw1}, state1} =
             ConnectorSocket.handle_in({req1, opcode: :text}, state)

    decoded1 = Jason.decode!(raw1)
    assert decoded1["type"] == "response"
    assert decoded1["result"]["ok"] == true
    assert decoded1["result"]["epoch"] == 1
    reg_id = decoded1["result"]["registration_id"]
    assert is_binary(reg_id) and reg_id != ""
    assert Map.get(state1.vmm_registrations, reg_id) == 1

    persisted = Repo.get!(Registration, reg_id)
    assert persisted.status == "ready"
    assert persisted.desired_enabled == true
    assert persisted.connected == true
    assert persisted.tenant_id == tenant_id
    assert persisted.group_id == group_id
    assert persisted.device_id == device_id
    assert persisted.authorizing_subject_id == user_id
    assert persisted.environment_id == env_id
    assert is_binary(persisted.initial_workload_id) and persisted.initial_workload_id != ""

    # Second vmm.register for the same (tenant_id, group_id, device_id) reuses the same row and bumps epoch to 2.
    req2 =
      Protocol.encode(%{
        "id" => "auto-2",
        "type" => "request",
        "method" => "vmm.register",
        "params" => %{}
      })

    assert {:push, {:text, raw2}, state2} =
             ConnectorSocket.handle_in({req2, opcode: :text}, state1)

    decoded2 = Jason.decode!(raw2)
    assert decoded2["type"] == "response"
    assert decoded2["result"]["registration_id"] == reg_id
    assert decoded2["result"]["epoch"] == 2
    assert Map.get(state2.vmm_registrations, reg_id) == 2
  end

  test "station_vmm lease renew and re-acquire refresh authorization_expires_at beyond 7 days" do
    reg = start_isolated_registry()
    reg_id = unique_reg_id("seven-day")
    now = SystemsClock.utc_now()

    # Start with a registration whose authorization_expires_at is already expired (> 7 days ago).
    insert_registration!(reg_id, %{
      authorization_expires_at: DateTime.add(now, -3_600, :second)
    })

    {:ok, owner} = StubOwner.start_link()

    # Acquiring a lease refreshes authorization_expires_at instead of failing with :authorization_expired.
    assert {:ok, entry} =
             StationVMM.register_host(
               reg_id,
               %{
                 station_id: @valid_station_id,
                 env_id: "env-7d",
                 tenant_id: "tenant-1",
                 group_id: "group-1",
                 owner_pid: owner,
                 now: now
               },
               reg
             )

    assert entry.epoch == 1
    after_acquire = Repo.get!(Registration, reg_id)

    assert DateTime.compare(
             after_acquire.authorization_expires_at,
             DateTime.add(now, 6 * 86_400, :second)
           ) == :gt

    # 8 days later (past the 7-day window): heartbeat renew MUST succeed and refresh authorization_expires_at.
    day_8 = DateTime.add(now, 8 * 86_400, :second)

    assert {:ok, renewed_until} =
             StationVMM.renew_host(reg_id, 1, now: day_8, lease_ttl_ms: 60_000)

    assert DateTime.compare(renewed_until, day_8) == :gt

    after_renew = Repo.get!(Registration, reg_id)

    assert DateTime.compare(
             after_renew.authorization_expires_at,
             DateTime.add(day_8, 6 * 86_400, :second)
           ) == :gt

    assert {:ok, %{epoch: 1}} = StationVMM.lookup(reg_id, now: day_8)

    :ok = SystemsRuntime.Server.stop(owner)
    assert :ok == StationVMM.await_pending_releases(reg)
  end

  test "StationVMM and Protocol accept full lifecycle vmm.* methods" do
    for method <- [
          "vmm.container.create",
          "vmm.container.start",
          "vmm.container.list",
          "vmm.container.stop",
          "vmm.container.delete",
          "vmm.image.list",
          "vmm.image.import",
          "vmm.volume.create",
          "vmm.volume.list",
          "vmm.volume.delete",
          "vmm.process.start",
          "vmm.process.write",
          "vmm.process.tail",
          "vmm.process.stop"
        ] do
      assert StationVMM.vmm_method?(method), "expected #{method} to be accepted"
      assert Protocol.timeout(method) >= 30_000
    end
  end

  test "pure station_vmm release and reap clear connected while idle legacy gateway control connection stays online" do
    now = SystemsClock.utc_now()
    pure_id = unique_reg_id("pure-conn")
    idle_gw_id = unique_reg_id("idle-gw-conn")

    insert_registration!(pure_id, %{connected: false, current_gateway_instance_id: nil})

    insert_registration!(idle_gw_id, %{
      connected: true,
      current_gateway_instance_id: "gw-idle-1",
      current_connection_epoch: "epoch-idle-1"
    })

    {:ok, pure_lease1} =
      StationVMMLease.acquire_lease(
        pure_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-pure-1",
          tenant_id: "tenant-1",
          group_id: "group-1"
        },
        now: now,
        lease_ttl_ms: 10_000
      )

    assert Repo.get!(Registration, pure_id).connected == true
    assert :ok == StationVMMLease.release_lease(pure_id, pure_lease1.epoch, now: now)
    assert Repo.get!(Registration, pure_id).connected == false

    {:ok, pure_lease2} =
      StationVMMLease.acquire_lease(
        pure_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-pure-2",
          tenant_id: "tenant-1",
          group_id: "group-1"
        },
        now: now,
        lease_ttl_ms: 10_000
      )

    assert Repo.get!(Registration, pure_id).connected == true
    past = DateTime.add(pure_lease2.lease_expires_at, 1, :second)
    assert {:ok, reaped} = StationVMMLease.reap_expired_leases(64, now: past)
    assert reaped >= 1
    assert Repo.get!(Registration, pure_id).connected == false

    # Legacy gateway with live control connection and ZERO workloads/sessions stays online when Station releases/reaps.
    {:ok, idle_lease1} =
      StationVMMLease.acquire_lease(
        idle_gw_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-idle-1",
          tenant_id: "tenant-1",
          group_id: "group-1"
        },
        now: now,
        lease_ttl_ms: 10_000
      )

    assert :ok == StationVMMLease.release_lease(idle_gw_id, idle_lease1.epoch, now: now)
    assert Repo.get!(Registration, idle_gw_id).connected == true

    # Once legacy gateway control connection disconnects (clearing current_gateway_instance_id),
    # Station remains online while leased, then releasing Station transitions node offline.
    {:ok, idle_lease2} =
      StationVMMLease.acquire_lease(
        idle_gw_id,
        %{
          station_id: @valid_station_id,
          env_id: "env-idle-2",
          tenant_id: "tenant-1",
          group_id: "group-1"
        },
        lease_ttl_ms: 60_000
      )

    assert {:ok, _} =
             SalixStore.AgentVMM.mark_connection_lost(idle_gw_id, "gw-idle-1", "epoch-idle-1")

    after_gw_lost = Repo.get!(Registration, idle_gw_id)
    assert after_gw_lost.connected == true
    assert is_nil(after_gw_lost.current_gateway_instance_id)

    assert :ok == StationVMMLease.release_lease(idle_gw_id, idle_lease2.epoch)
    assert Repo.get!(Registration, idle_gw_id).connected == false
  end

  test "auto-register backfills environment on reconnect, enforces 4-tuple ownership, and preserves disabled/revoked invariants" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "tenant-bf-#{uniq}"
    group_id = "group-bf-#{uniq}"
    other_group_id = "group-other-#{uniq}"
    user_id = "user-bf-#{uniq}"
    device_id = "dev-bf-#{uniq}"

    # Create an environment belonging to ANOTHER group in the same tenant to ensure no cross-group bind.
    {:ok, pool} = SalixStore.Compute.ensure_managed_default_pool(tenant_id, "agent_vmm")

    {:ok, other_env} =
      SalixStore.Compute.ensure_environment(%{
        id: "env-other-#{uniq}",
        tenant_id: tenant_id,
        owner_type: "group",
        owner_id: other_group_id,
        pool_id: pool.id,
        retention: %{"mode" => "retain"}
      })

    # 1. First auto-register before group's own environment exists (even if cross-group env_id passed).
    {:ok, lease1} =
      StationVMMLease.acquire_lease(
        nil,
        %{
          station_id: @valid_station_id,
          env_id: "sock-bf-1",
          tenant_id: tenant_id,
          group_id: group_id,
          device_id: device_id,
          user_id: user_id,
          environment_id: other_env.id,
          auto_register: true
        }
      )

    reg1 = Repo.get!(Registration, lease1.registration_id)
    assert is_nil(reg1.environment_id)
    assert is_nil(reg1.initial_workload_id)

    # 2. Different user_id on the same 4-tuple is rejected.
    assert {:error, :user_mismatch} =
             StationVMMLease.acquire_lease(
               nil,
               %{
                 station_id: @valid_station_id,
                 env_id: "sock-bf-wrong-user",
                 tenant_id: tenant_id,
                 group_id: group_id,
                 device_id: device_id,
                 user_id: "other-user-#{uniq}",
                 auto_register: true
               }
             )

    # 3. Once the group's own environment becomes ready, reconnect backfills environment_id + ProviderBinding + workload.
    {:ok, own_env} =
      SalixStore.Compute.ensure_environment(%{
        id: "env-own-#{uniq}",
        tenant_id: tenant_id,
        owner_type: "group",
        owner_id: group_id,
        pool_id: pool.id,
        retention: %{"mode" => "retain"}
      })

    {:ok, lease2} =
      StationVMMLease.acquire_lease(
        nil,
        %{
          station_id: @valid_station_id,
          env_id: "sock-bf-2",
          tenant_id: tenant_id,
          group_id: group_id,
          device_id: device_id,
          user_id: user_id,
          auto_register: true
        }
      )

    assert lease2.registration_id == lease1.registration_id
    assert lease2.epoch == 2

    reg2 = Repo.get!(Registration, lease2.registration_id)
    assert reg2.environment_id == own_env.id
    assert is_binary(reg2.initial_workload_id) and reg2.initial_workload_id != ""

    # 3b. Pre-existing row with environment_id already set but missing ProviderBinding recreates it on acquire_lease.
    retry_reg_id = unique_reg_id("retry-binding")

    insert_registration!(retry_reg_id, %{
      tenant_id: tenant_id,
      group_id: group_id,
      device_id: "dev-retry-#{uniq}",
      environment_id: own_env.id
    })

    {:ok, _retry_lease} =
      StationVMMLease.acquire_lease(
        retry_reg_id,
        %{
          station_id: @valid_station_id,
          env_id: "sock-bf-retry",
          tenant_id: tenant_id,
          group_id: group_id,
          device_id: "dev-retry-#{uniq}",
          user_id: user_id,
          auto_register: true
        }
      )

    assert Repo.exists?(
             from(b in SalixStore.Compute.ProviderBinding,
               where:
                 b.environment_id == ^own_env.id and b.provider == "agent_vmm" and
                   b.provider_ref == ^retry_reg_id
             )
           )

    # 4. Explicitly disabled row is never re-enabled or duplicated.
    Repo.update_all(
      from(r in Registration, where: r.id == ^reg2.id),
      set: [desired_enabled: false]
    )

    assert {:error, :registration_disabled} =
             StationVMMLease.acquire_lease(
               nil,
               %{
                 station_id: @valid_station_id,
                 env_id: "sock-bf-disabled",
                 tenant_id: tenant_id,
                 group_id: group_id,
                 device_id: device_id,
                 user_id: user_id,
                 auto_register: true
               }
             )

    assert Repo.get!(Registration, reg2.id).desired_enabled == false

    # 5. Explicitly revoked row is never reactivated or duplicated, even when registration_id is omitted.
    Repo.update_all(
      from(r in Registration, where: r.id == ^reg2.id),
      set: [status: "revoked"]
    )

    assert {:error, :registration_revoked} =
             StationVMMLease.acquire_lease(
               nil,
               %{
                 station_id: @valid_station_id,
                 env_id: "sock-bf-revoked",
                 tenant_id: tenant_id,
                 group_id: group_id,
                 device_id: device_id,
                 user_id: user_id,
                 auto_register: true
               }
             )

    assert Repo.aggregate(
             from(r in Registration,
               where:
                 r.tenant_id == ^tenant_id and r.group_id == ^group_id and
                   r.device_id == ^device_id
             ),
             :count,
             :id
           ) == 1
  end
end
