defmodule Comma.Synchronicity.EnrollDeviceTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.Comma"]
  import Ecto.Query
  require SystemsClock

  alias Comma.Data.Workspace
  alias Comma.Repo

  defmodule Stub do
    @behaviour Comma.Synchronicity.Client

    @impl true
    def provision_workspace(workspace_id, _name, _owner) do
      {:ok,
       %{
         sync_org_id: "org-" <> workspace_id,
         sync_network_id: "net-" <> workspace_id,
         sync_user_id: "su",
         created: true
       }}
    end

    @impl true
    def enroll_device(workspace_id, nk, label, owner) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:enroll, workspace_id, nk, label, owner}
      )

      {:ok,
       %{
         device_id: "dev-" <> workspace_id,
         network: "default",
         domain: "default.comma-x.sync.test",
         created: true
       }}
    end

    @impl true
    def mint_api_key(_workspace_id, _owner, _name), do: {:error, {:retryable, :unused}}

    @impl true
    def revoke_api_key(_workspace_id, _key_id), do: {:error, {:retryable, :unused}}
  end

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  defp configure do
    SystemsRuntime.put_env(:comma_core, :synchronicity,
      base_url: "http://sync.test",
      provisioning_secret: String.duplicate("x", 32)
    )

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, Stub)

    on_exit(fn ->
      SystemsRuntime.delete_env(:comma_core, :synchronicity)
      SystemsRuntime.delete_env(:comma_core, :synchronicity_client)
    end)
  end

  defp unique(prefix),
    do: prefix <> "-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

  defp new_user, do: Comma.Accounts.create_user(%{"email" => unique("dev") <> "@comma.test"})

  defp workspace(network_id) do
    {:ok, user} = new_user()
    workspace_id = unique("wsp")
    {:ok, _} = Comma.Workspaces.create_for_user(user["id"], %{"workspace_id" => workspace_id})

    if is_binary(network_id) do
      Repo.update_all(
        from(w in Workspace, where: w.id == ^workspace_id),
        set: [sync_org_id: "org-" <> workspace_id, sync_network_id: network_id]
      )
    end

    user["id"]
  end

  test "enrolls a provisioned Workspace's device and passes the owner subject" do
    configure()
    user_id = workspace("net-1")

    assert {:ok, %{device_id: "dev-" <> _, domain: "default.comma-x.sync.test", created: true}} =
             Comma.Synchronicity.enroll_device(user_id, "nk-z32", "laptop")

    assert_received {:enroll, _workspace_id, "nk-z32", "laptop", %{subject: ^user_id}}
  end

  defmodule CountingBarrierStub do
    @behaviour Comma.Synchronicity.Client

    def configure(opts), do: :persistent_term.put({__MODULE__, :cfg}, opts)
    def clear, do: :persistent_term.erase({__MODULE__, :cfg})

    @impl true
    def provision_workspace(workspace_id, _name, _owner) do
      cfg = :persistent_term.get({__MODULE__, :cfg})
      :atomics.add(cfg.provision_calls, 1, 1)

      if pid = cfg[:notify_pid] do
        SystemsRuntime.Proc.send(
          pid,
          {:provision_entered, workspace_id, SystemsRuntime.Proc.self()}
        )

        receive do
          :release -> :ok
        end
      end

      {:ok,
       %{
         sync_org_id: "org-" <> workspace_id,
         sync_network_id: "net-" <> workspace_id,
         sync_user_id: "su",
         created: true
       }}
    end

    @impl true
    def enroll_device(workspace_id, nk, _label, _owner) do
      cfg = :persistent_term.get({__MODULE__, :cfg})
      :atomics.add(cfg.enroll_calls, 1, 1)

      if pid = cfg[:notify_pid] do
        SystemsRuntime.Proc.send(
          pid,
          {:enroll_entered, workspace_id, nk, SystemsRuntime.Proc.self()}
        )

        receive do
          :release -> :ok
        end
      end

      case cfg[:enroll_result] do
        {:error, _} = err ->
          err

        _ ->
          {:ok,
           %{
             device_id: "dev-" <> workspace_id,
             network: "default",
             domain: "default.comma-x.sync.test",
             created: true
           }}
      end
    end

    @impl true
    def mint_api_key(_workspace_id, _owner, _name), do: {:error, {:retryable, :unused}}

    @impl true
    def revoke_api_key(_workspace_id, _key_id), do: {:error, {:retryable, :unused}}
  end

  test "coalesces 100 concurrent identical enroll_device requests into 1 upstream call" do
    configure()
    user_id = workspace("net-coalesce")
    enroll_calls = :atomics.new(1, [])
    provision_calls = :atomics.new(1, [])
    test_pid = SystemsRuntime.Proc.self()

    CountingBarrierStub.configure(%{
      enroll_calls: enroll_calls,
      provision_calls: provision_calls,
      notify_pid: test_pid
    })

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, CountingBarrierStub)
    on_exit(&CountingBarrierStub.clear/0)

    tasks =
      for _ <- 1..100 do
        Task.async(fn ->
          Comma.Synchronicity.enroll_device(user_id, "nk-burst", "laptop")
        end)
      end

    leader_pid =
      receive do
        {:enroll_entered, _ws_id, "nk-burst", pid} -> pid
      end

    # Wait deterministically until all 99 followers are registered in Singleflight before releasing leader.
    wait_for_waiters = fn wait_for_waiters ->
      state = :sys.get_state(Comma.Synchronicity.Singleflight)

      total_waiters =
        state.flights
        |> Map.values()
        |> Enum.map(&map_size(&1.waiters))
        |> Enum.sum()

      if total_waiters < 99 do
        :erlang.yield()
        wait_for_waiters.(wait_for_waiters)
      end
    end

    wait_for_waiters.(wait_for_waiters)
    SystemsRuntime.Proc.send(leader_pid, :release)

    results = Task.await_many(tasks, :infinity)
    assert length(results) == 100
    assert Enum.all?(results, &match?({:ok, %{device_id: "dev-" <> _}}, &1))
    assert :atomics.get(enroll_calls, 1) == 1
  end

  test "provision_workspace coalesces identical workspaces while running distinct workspaces concurrently" do
    configure()
    _u1 = workspace(nil)
    _u2 = workspace(nil)

    [ws1, ws2] =
      Repo.all(from(w in Workspace, order_by: [desc: w.inserted_at], limit: 2))

    enroll_calls = :atomics.new(1, [])
    provision_calls = :atomics.new(1, [])
    test_pid = SystemsRuntime.Proc.self()

    CountingBarrierStub.configure(%{
      enroll_calls: enroll_calls,
      provision_calls: provision_calls,
      notify_pid: test_pid
    })

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, CountingBarrierStub)
    on_exit(&CountingBarrierStub.clear/0)

    t1a = Task.async(fn -> Comma.Synchronicity.provision_workspace(ws1) end)
    t1b = Task.async(fn -> Comma.Synchronicity.provision_workspace(ws1) end)
    t2 = Task.async(fn -> Comma.Synchronicity.provision_workspace(ws2) end)

    # Both distinct workspaces enter upstream concurrently without blocking each other.
    entered =
      for _ <- 1..2, into: %{} do
        receive do
          {:provision_entered, ws_id, pid} -> {ws_id, pid}
        end
      end

    assert MapSet.new(Map.keys(entered)) == MapSet.new([ws1.id, ws2.id])

    # Wait until t1b is queued as a waiter on ws1's flight before releasing leaders.
    wait_for_ws1_waiter = fn wait_for_ws1_waiter ->
      state = :sys.get_state(Comma.Synchronicity.Singleflight)

      with mon when is_reference(mon) <- Map.get(state.active, {:provision_workspace, ws1.id}),
           %{waiters: waiters} when map_size(waiters) > 0 <- Map.get(state.flights, mon) do
        :ok
      else
        _ ->
          :erlang.yield()
          wait_for_ws1_waiter.(wait_for_ws1_waiter)
      end
    end

    wait_for_ws1_waiter.(wait_for_ws1_waiter)

    for pid <- Map.values(entered), do: SystemsRuntime.Proc.send(pid, :release)

    assert {:ok, %{sync_network_id: "net-" <> _}} = Task.await(t1a, :infinity)
    assert {:ok, %{sync_network_id: "net-" <> _}} = Task.await(t1b, :infinity)
    assert {:ok, %{sync_network_id: "net-" <> _}} = Task.await(t2, :infinity)
    assert :atomics.get(provision_calls, 1) == 2
  end

  test "Singleflight recovers from killed/raising leader via bounded takeover and bypasses re-entrant calls" do
    alias Comma.Synchronicity.Singleflight
    test_pid = SystemsRuntime.Proc.self()
    key = {:sf_kill_test, SystemsRuntime.Proc.unique_integer([:positive])}

    # 1) Leader is brutally killed -> follower takes over and succeeds.
    leader =
      Task.async(fn ->
        Singleflight.run(key, fn ->
          SystemsRuntime.Proc.send(test_pid, {:leader_started, SystemsRuntime.Proc.self()})

          receive do
            :never -> :ok
          end
        end)
      end)

    leader_pid =
      receive do
        {:leader_started, pid} -> pid
      end

    follower =
      Task.async(fn ->
        Singleflight.run(key, fn -> {:ok, :taken_over} end)
      end)

    # Ensure follower has joined the flight before killing leader.
    wait_for_follower = fn wait_for_follower ->
      state = :sys.get_state(Singleflight)

      with mon when is_reference(mon) <- Map.get(state.active, key),
           %{waiters: waiters} when map_size(waiters) == 1 <- Map.get(state.flights, mon) do
        :ok
      else
        _ ->
          :erlang.yield()
          wait_for_follower.(wait_for_follower)
      end
    end

    wait_for_follower.(wait_for_follower)
    Process.exit(leader_pid, :kill)
    _ = Task.shutdown(leader, :brutal_kill)
    assert {:ok, :taken_over} = Task.await(follower, :infinity)

    # 2) Leader raises and takeover follower also raises -> remaining waiter gets bounded crash error.
    crash_key = {:sf_double_crash, SystemsRuntime.Proc.unique_integer([:positive])}

    t_leader =
      Task.async(fn ->
        try do
          Singleflight.run(crash_key, fn ->
            SystemsRuntime.Proc.send(test_pid, {:crash_leader_ready, SystemsRuntime.Proc.self()})

            receive do
              :go_crash -> raise "boom 1"
            end
          end)
        rescue
          e -> {:rescued, Exception.message(e)}
        end
      end)

    crash_leader_pid =
      receive do
        {:crash_leader_ready, pid} -> pid
      end

    takeover_fun = fn ->
      SystemsRuntime.Proc.send(test_pid, {:takeover_ready, SystemsRuntime.Proc.self()})

      receive do
        :go_crash_2 -> raise "boom 2"
      end
    end

    t_w1 =
      Task.async(fn ->
        try do
          Singleflight.run(crash_key, takeover_fun)
        rescue
          e -> {:rescued, Exception.message(e)}
        end
      end)

    t_w2 =
      Task.async(fn ->
        try do
          Singleflight.run(crash_key, takeover_fun)
        rescue
          e -> {:rescued, Exception.message(e)}
        end
      end)

    wait_for_waiter_count = fn wait_for_waiter_count, expected ->
      state = :sys.get_state(Singleflight)

      with mon when is_reference(mon) <- Map.get(state.active, crash_key),
           %{waiters: waiters} when map_size(waiters) == expected <- Map.get(state.flights, mon) do
        :ok
      else
        _ ->
          :erlang.yield()
          wait_for_waiter_count.(wait_for_waiter_count, expected)
      end
    end

    wait_for_waiter_count.(wait_for_waiter_count, 2)
    SystemsRuntime.Proc.send(crash_leader_pid, :go_crash)

    assert {:rescued, "boom 1"} = Task.await(t_leader, :infinity)

    takeover_pid =
      receive do
        {:takeover_ready, pid} -> pid
      end

    wait_for_waiter_count.(wait_for_waiter_count, 1)
    SystemsRuntime.Proc.send(takeover_pid, :go_crash_2)

    results = Enum.sort([Task.await(t_w1, :infinity), Task.await(t_w2, :infinity)])

    assert results == [
             {:error, {:retryable, :singleflight_leader_crashed}},
             {:rescued, "boom 2"}
           ]

    # 3) Re-entrant call with same key on same process bypasses instead of deadlocking.
    reentrant_key = {:sf_reentrant, SystemsRuntime.Proc.unique_integer([:positive])}

    assert {:ok, :inner} =
             Singleflight.run(reentrant_key, fn ->
               Singleflight.run(reentrant_key, fn -> {:ok, :inner} end)
             end)

    # 4) Killed or timed-out waiters are cleaned from flight.waiters and waiter_mons immediately.
    cleanup_key = {:sf_waiter_cleanup, SystemsRuntime.Proc.unique_integer([:positive])}

    cleanup_leader =
      Task.async(fn ->
        Singleflight.run(cleanup_key, fn ->
          SystemsRuntime.Proc.send(test_pid, {:cleanup_leader_ready, SystemsRuntime.Proc.self()})

          receive do
            :finish_cleanup -> {:ok, :done}
          end
        end)
      end)

    cleanup_leader_pid =
      receive do
        {:cleanup_leader_ready, pid} -> pid
      end

    dying_waiter =
      spawn(fn ->
        Singleflight.run(cleanup_key, fn -> {:ok, :unused} end)
      end)

    wait_for_cleanup_waiters = fn wait_for_cleanup_waiters, expected ->
      state = :sys.get_state(Singleflight)

      with mon when is_reference(mon) <- Map.get(state.active, cleanup_key),
           %{waiters: waiters} when map_size(waiters) == expected <- Map.get(state.flights, mon) do
        :ok
      else
        _ ->
          :erlang.yield()
          wait_for_cleanup_waiters.(wait_for_cleanup_waiters, expected)
      end
    end

    dying_ref = Process.monitor(dying_waiter)
    wait_for_cleanup_waiters.(wait_for_cleanup_waiters, 1)
    Process.exit(dying_waiter, :kill)

    receive do
      {:DOWN, ^dying_ref, :process, ^dying_waiter, _reason} -> :ok
    end

    wait_for_cleanup_waiters.(wait_for_cleanup_waiters, 0)

    assert {:error, {:retryable, :singleflight_timeout}} =
             Singleflight.run(cleanup_key, fn -> {:ok, :unused} end, timeout_ms: 0)

    # Already-expired absolute deadline fails immediately without invoking fun.
    expired_calls = :atomics.new(1, [])

    assert {:error, {:retryable, :singleflight_timeout}} =
             Singleflight.run(
               {:sf_expired, SystemsRuntime.Proc.unique_integer([:positive])},
               fn ->
                 :atomics.add(expired_calls, 1, 1)
                 {:ok, :should_not_run}
               end,
               deadline_ms: SystemsClock.monotonic_time(:millisecond)
             )

    assert :atomics.get(expired_calls, 1) == 0

    wait_for_cleanup_waiters.(wait_for_cleanup_waiters, 0)
    SystemsRuntime.Proc.send(cleanup_leader_pid, :finish_cleanup)
    assert {:ok, :done} = Task.await(cleanup_leader, :infinity)
  end

  test "Singleflight advances virtual clock cleanly under SystemsClock.manual(drive: true)" do
    alias Comma.Synchronicity.Singleflight

    test_pid = SystemsRuntime.Proc.self()
    key = {:sf_vclock, SystemsRuntime.Proc.unique_integer([:positive])}
    calls = :atomics.new(1, [])

    t0 = SystemsClock.monotonic_time(:millisecond)

    leader =
      Task.async(fn ->
        Singleflight.run(key, fn ->
          :atomics.add(calls, 1, 1)
          SystemsRuntime.Proc.send(test_pid, :leader_in_flight)
          SystemsClock.sleep(250)
          {:ok, :after_retry}
        end)
      end)

    receive do
      :leader_in_flight -> :ok
    end

    # The clock owner (this test process) joins as a waiter while the background
    # leader is parked inside SystemsClock.sleep(250). With SystemsClock.vreceive,
    # the virtual clock drives forward instead of deadlocking.
    assert {:ok, :after_retry} = Singleflight.run(key, fn -> {:ok, :should_not_run} end)
    assert {:ok, :after_retry} = Task.await(leader, :infinity)
    assert :atomics.get(calls, 1) == 1
    assert SystemsClock.monotonic_time(:millisecond) - t0 >= 250
  end

  defmodule SelfHealClientStub do
    @behaviour Comma.Synchronicity.Client

    def configure(cfg), do: :persistent_term.put({__MODULE__, :cfg}, cfg)
    def clear, do: :persistent_term.erase({__MODULE__, :cfg})

    @impl true
    def provision_workspace(workspace_id, _name, _owner) do
      cfg = :persistent_term.get({__MODULE__, :cfg})

      {:ok,
       %{
         sync_org_id: cfg[:sync_org_id] || "org-new-" <> workspace_id,
         sync_org_slug: cfg[:sync_org_slug] || "comma-new-" <> workspace_id,
         sync_network_id: cfg[:sync_network_id] || "net-new-" <> workspace_id,
         sync_user_id: "su",
         created: true
       }}
    end

    @impl true
    def enroll_device(_workspace_id, _nk, _label, _owner) do
      cfg = :persistent_term.get({__MODULE__, :cfg})
      cfg[:enroll_result] || {:error, :not_provisioned}
    end

    @impl true
    def mint_api_key(workspace_id, _owner, _name) do
      cfg = :persistent_term.get({__MODULE__, :cfg})
      seq = :atomics.add_get(cfg.mint_calls, 1, 1)
      key_id = "key-rebuilt-#{seq}"

      {:ok,
       %{
         key_id: key_id,
         token: "synch_#{key_id}",
         prefix: "synch_#{key_id}",
         org_id: cfg[:sync_org_id] || "org-new-" <> workspace_id,
         org_slug: cfg[:sync_org_slug] || "comma-new-" <> workspace_id,
         network: "default",
         expires_at: 0
       }}
    end

    @impl true
    def revoke_api_key(_workspace_id, key_id) do
      cfg = :persistent_term.get({__MODULE__, :cfg})

      if pid = cfg[:notify_pid] do
        SystemsRuntime.Proc.send(pid, {:revoked_key, key_id})
      end

      :ok
    end
  end

  defmodule SelfHealSalixStub do
    @behaviour Comma.Salix.Client

    def reset(bindings \\ %{}), do: :persistent_term.put({__MODULE__, :bindings}, bindings)
    def clear, do: :persistent_term.erase({__MODULE__, :bindings})
    def all, do: :persistent_term.get({__MODULE__, :bindings}, %{})

    @impl true
    def provision_workspace_scope(_workspace), do: :ok
    @impl true
    def resolve_workspace_scope(workspace), do: {:ok, workspace}
    @impl true
    def get_workspace_agent_models(_workspace), do: {:error, :unused}
    @impl true
    def update_workspace_agent_model(_workspace, _role, _model), do: {:error, :unused}
    @impl true
    def update_workspace_vm(_workspace, _vm), do: {:error, :unused}
    @impl true
    def create_group_conversation(_workspace, _attrs), do: {:error, :unused}
    @impl true
    def ensure_group_router_conversation(_workspace), do: {:error, :unused}
    @impl true
    def append_group_router_conversation_message(_workspace, _attrs), do: {:error, :unused}
    @impl true
    def list_group_conversations(_workspace, _opts), do: {:error, :unused}
    @impl true
    def search_group_tasks(_workspace, _query, _opts), do: {:error, :unused}
    @impl true
    def get_group_conversation(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def list_group_conversation_pins(_workspace), do: {:error, :unused}
    @impl true
    def pin_group_conversation(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def unpin_group_conversation(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def get_group_task_order(_workspace), do: {:error, :unused}
    @impl true
    def put_group_task_order(_workspace, _bucket, _ids), do: {:error, :unused}
    @impl true
    def conversation_activity_context(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def list_agent_skills(_workspace), do: {:error, :unused}
    @impl true
    def append_group_conversation_message(_workspace, _conversation_id, _attrs),
      do: {:error, :unused}

    @impl true
    def get_group_conversation_messages(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def read_agent_blob(_workspace, _agent_id, _ref, _max_bytes), do: {:error, :unused}
    def set_put_hook(fun), do: :persistent_term.put({__MODULE__, :put_hook}, fun)
    def clear_put_hook, do: :persistent_term.erase({__MODULE__, :put_hook})

    @impl true
    def read_agent_file(_workspace, _path, _max_bytes), do: {:error, :unused}
    @impl true
    def write_agent_file(_workspace, _path, _body), do: {:error, :unused}

    @impl true
    def drive_binding(%{"default_group_id" => group_id}) do
      case Map.get(all(), group_id) do
        nil -> {:error, :not_found}
        binding -> {:ok, binding}
      end
    end

    @impl true
    def put_drive_binding(%{"default_group_id" => group_id}, attrs) do
      if hook = :persistent_term.get({__MODULE__, :put_hook}, nil) do
        hook.(group_id, attrs)
      end

      current = Map.get(all(), group_id)

      cond do
        attrs["if_comma_enabled"] == true and is_map(current) and
            (current["source"] != "comma" or current["enabled"] == false) ->
          {:error, :operator_owned}

        attrs["if_comma_source"] == true and is_map(current) and current["source"] != "comma" ->
          {:error, :operator_owned}

        Map.has_key?(attrs, "if_api_key") and
            (not is_binary(attrs["if_api_key"]) or String.trim(attrs["if_api_key"]) == "" or
               not is_map(current) or current["api_key"] != attrs["if_api_key"]) ->
          {:error, :stale_api_key}

        attrs["if_not_exists"] == true and is_map(current) ->
          {:error, :concurrent_binding_update}

        Map.has_key?(attrs, "if_prev_api_key_id") and
            (not is_map(current) or
               String.trim(to_string(current["api_key_id"] || "")) !=
                 String.trim(to_string(attrs["if_prev_api_key_id"] || ""))) ->
          {:error, :concurrent_binding_update}

        Map.has_key?(attrs, "if_prev_sync_org_id") and
            (not is_map(current) or
               String.trim(to_string(current["sync_org_id"] || "")) !=
                 String.trim(to_string(attrs["if_prev_sync_org_id"] || ""))) ->
          {:error, :concurrent_binding_update}

        Map.has_key?(attrs, "if_prev_org_slug") and
            (not is_map(current) or
               String.trim(to_string(current["org_slug"] || "")) !=
                 String.trim(to_string(attrs["if_prev_org_slug"] || ""))) ->
          {:error, :concurrent_binding_update}

        true ->
          base = current || %{"enabled" => true, "retired_key_ids" => []}
          invalidate? = attrs["invalidate_comma_key"] == true

          invalidated_prev =
            if invalidate? and is_binary(base["api_key_id"]) and base["api_key_id"] != "",
              do: [base["api_key_id"]],
              else: []

          added = List.wrap(attrs["add_retired_key_ids"]) ++ invalidated_prev
          removed = MapSet.new(List.wrap(attrs["remove_retired_key_ids"]))
          deferred = MapSet.new(List.wrap(attrs["defer_retired_key_ids"]))

          retired_base =
            (List.wrap(base["retired_key_ids"]) ++ added)
            |> Enum.uniq()
            |> Enum.reject(&MapSet.member?(removed, &1))

          retired =
            if MapSet.size(deferred) == 0 do
              retired_base
            else
              {to_back, keep_front} = Enum.split_with(retired_base, &MapSet.member?(deferred, &1))
              keep_front ++ to_back
            end

          clean_attrs =
            Map.drop(attrs, [
              "add_retired_key_ids",
              "remove_retired_key_ids",
              "defer_retired_key_ids",
              "if_comma_enabled",
              "if_comma_source",
              "if_api_key",
              "if_not_exists",
              "if_prev_api_key_id",
              "if_prev_sync_org_id",
              "if_prev_org_slug",
              "invalidate_comma_key"
            ])

          merged =
            base
            |> Map.merge(clean_attrs)
            |> then(fn map ->
              if invalidate? do
                map
                |> Map.put("api_key", "")
                |> Map.put("api_key_id", "")
              else
                map
              end
            end)
            |> Map.put("retired_key_ids", retired)
            |> Map.put("group_id", group_id)

          :persistent_term.put({__MODULE__, :bindings}, Map.put(all(), group_id, merged))
          {:ok, Map.delete(merged, "api_key")}
      end
    end
  end

  test "enroll_device :not_provisioned non-destructively enqueues self-heal and re-mints Drive binding across org rebuilds" do
    configure()
    user_id = workspace("net-stale-1")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: "org-old-1",
        sync_network_id: "net-stale-1"
      ]
    )

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)
    SystemsRuntime.put_env(:comma_core, :synchronicity_client, SelfHealClientStub)

    on_exit(fn ->
      SelfHealClientStub.clear()
      SelfHealSalixStub.clear()

      case prev_salix do
        nil -> SystemsRuntime.delete_env(:comma_core, :salix_client)
        val -> SystemsRuntime.put_env(:comma_core, :salix_client, val)
      end
    end)

    # Seed existing comma-managed binding belonging to the old org.
    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "http://sync.test",
        "org_slug" => "comma-old-slug",
        "sync_org_id" => "org-old-1",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_old_key",
        "api_key_id" => "key-old-1",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    # Even if an :executing SynchronicityProvision job is already finishing up,
    # a fresh :not_provisioned must still enqueue a follow-up re-check job.
    {:ok, executing_job} =
      Repo.insert(
        Comma.Workers.SynchronicityProvision.new(
          %{"workspace_id" => ws.id},
          state: "executing"
        )
      )

    mint_calls = :atomics.new(1, [])

    SelfHealClientStub.configure(%{
      mint_calls: mint_calls,
      notify_pid: SystemsRuntime.Proc.self(),
      sync_org_id: "org-rebuilt-2",
      sync_org_slug: "comma-rebuilt-slug",
      sync_network_id: "net-rebuilt-2",
      enroll_result: {:error, :not_provisioned}
    })

    assert {:error, :not_provisioned} =
             Comma.Synchronicity.enroll_device(user_id, "nk-stale", "laptop")

    # Non-destructive: local sync_org_id / sync_network_id are NOT wiped during enroll_device.
    still_set = Repo.get!(Workspace, ws.id)
    assert still_set.sync_org_id == "org-old-1"
    assert still_set.sync_network_id == "net-stale-1"

    available_jobs =
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "Comma.Workers.SynchronicityProvision" and
              j.state == "available"
        )
      )

    # While the earlier :executing job is still running, the recheck job snoozes
    # instead of racing across replicas; once the earlier job completes, it runs fresh.
    assert [recheck_job] = Enum.filter(available_jobs, &(&1.args["workspace_id"] == ws.id))
    assert {:snooze, 1} = Comma.Workers.SynchronicityProvision.perform(recheck_job)

    Repo.update_all(
      from(j in Oban.Job, where: j.id == ^executing_job.id),
      set: [state: "completed"]
    )

    # Case 1: Oban.drain_queue rebuilds org with a new org_slug + new org_id,
    # updating Workspace IDs, Salix binding (api_key, org_slug, sync_org_id),
    # revoking the old key, and updating status/2.
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)

    healed_ws = Repo.get!(Workspace, ws.id)
    assert healed_ws.sync_org_id == "org-rebuilt-2"
    assert healed_ws.sync_network_id == "net-rebuilt-2"
    assert :atomics.get(mint_calls, 1) == 1
    assert_received {:revoked_key, "key-old-1"}

    assert {:ok, binding1} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    assert binding1["org_slug"] == "comma-rebuilt-slug"
    assert binding1["sync_org_id"] == "org-rebuilt-2"
    assert binding1["api_key"] == "synch_key-rebuilt-1"

    assert {:ok, %{status: "ready", agent_access: true, org_slug: "comma-rebuilt-slug"}} =
             Comma.Synchronicity.status(user_id, workspace_id: ws.id)

    # Case 2: Control plane rebuilds org with the SAME org_slug but a NEW org_id,
    # and the worker crashes right after provision_workspace before ensure_agent_key.
    # Because provision_workspace stamped the stale sync_org_id on the binding before
    # persisting the new Workspace IDs, a subsequent ensure_agent_key/1 retry still
    # detects the mismatch and re-mints!
    SelfHealClientStub.configure(%{
      mint_calls: mint_calls,
      notify_pid: SystemsRuntime.Proc.self(),
      sync_org_id: "org-rebuilt-3",
      sync_org_slug: "comma-rebuilt-slug",
      sync_network_id: "net-rebuilt-3"
    })

    # Also test a legacy binding that lacks "sync_org_id" before org rebuild:
    SelfHealSalixStub.reset(%{
      group_id => Map.delete(binding1, "sync_org_id")
    })

    assert {:ok, %{sync_org_id: "org-rebuilt-3"}} =
             Comma.Synchronicity.provision_workspace(healed_ws)

    # Even before ensure_agent_key runs, provision_workspace atomically invalidated
    # the old Comma-managed key and recorded the new org id so status/2 immediately
    # reports agent_access: false instead of serving a dead key from the old org.
    assert {:ok, invalidated} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    assert invalidated["sync_org_id"] == "org-rebuilt-3"
    assert invalidated["api_key"] == ""
    assert invalidated["api_key_id"] == ""
    assert "key-rebuilt-1" in invalidated["retired_key_ids"]

    assert {:ok, %{status: "ready", provisioned: true, agent_access: false, org_slug: nil}} =
             Comma.Synchronicity.status(user_id, workspace_id: ws.id)

    # Simulated Oban retry calling ensure_agent_key/1 without `provisioned` still re-mints:
    reloaded_v3 = Repo.get!(Workspace, ws.id)
    assert {:ok, :minted} = Comma.Synchronicity.ensure_agent_key(reloaded_v3)
    assert :atomics.get(mint_calls, 1) == 2
    assert_received {:revoked_key, "key-rebuilt-1"}

    assert {:ok, binding2} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    assert binding2["org_slug"] == "comma-rebuilt-slug"
    assert binding2["sync_org_id"] == "org-rebuilt-3"
    assert binding2["api_key"] == "synch_key-rebuilt-2"

    # Case 3: Operator-owned ("manual") and disabled ("enabled" => false) bindings
    # are NEVER overwritten during org rebuild.
    SelfHealClientStub.configure(%{
      mint_calls: mint_calls,
      notify_pid: SystemsRuntime.Proc.self(),
      sync_org_id: "org-rebuilt-4",
      sync_org_slug: "comma-rebuilt-4",
      sync_network_id: "net-rebuilt-4"
    })

    manual_binding = %{
      "base_url" => "http://custom.sync.test",
      "org_slug" => "operator-org",
      "network" => "default",
      "space" => "comma-drive",
      "api_key" => "synch_operator_key",
      "api_key_id" => "key-op",
      "retired_key_ids" => [],
      "source" => "manual",
      "enabled" => true
    }

    SelfHealSalixStub.reset(%{group_id => manual_binding})

    assert {:ok, provisioned4} = Comma.Synchronicity.provision_workspace(reloaded_v3)
    assert {:ok, :manual} = Comma.Synchronicity.ensure_agent_key(reloaded_v3, provisioned4)
    assert :atomics.get(mint_calls, 1) == 2

    assert {:ok, ^manual_binding} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    disabled_binding = %{
      "base_url" => "http://sync.test",
      "org_slug" => "comma-old-disabled",
      "sync_org_id" => "org-rebuilt-3",
      "network" => "default",
      "space" => "comma-drive",
      "api_key" => "synch_disabled_key",
      "api_key_id" => "key-disabled",
      "retired_key_ids" => [],
      "source" => "comma",
      "enabled" => false
    }

    SelfHealSalixStub.reset(%{group_id => disabled_binding})

    reloaded_v4 = Repo.get!(Workspace, ws.id)

    SelfHealClientStub.configure(%{
      mint_calls: mint_calls,
      notify_pid: SystemsRuntime.Proc.self(),
      sync_org_id: "org-rebuilt-5",
      sync_org_slug: "comma-rebuilt-5",
      sync_network_id: "net-rebuilt-5"
    })

    assert {:ok, provisioned5} = Comma.Synchronicity.provision_workspace(reloaded_v4)
    assert {:ok, :present} = Comma.Synchronicity.ensure_agent_key(reloaded_v4, provisioned5)
    assert :atomics.get(mint_calls, 1) == 2

    assert {:ok, ^disabled_binding} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
  end

  test "status/2 enqueues SynchronicityProvision at most once when both sync_org_id and Drive binding are missing" do
    configure()
    user_id = workspace(nil)
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))

    # Legacy partially-migrated workspace: sync_network_id present (so status hits the
    # ready branch AND checks binding_status/1), while sync_org_id is nil and the
    # Salix Drive binding is missing.
    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [status: "active", sync_network_id: "net-legacy", sync_org_id: nil]
    )

    defmodule MissingBindingSalix do
      def drive_binding(_scope) do
        if counter = :persistent_term.get({__MODULE__, :calls}, nil) do
          :atomics.add(counter, 1, 1)
        end

        {:error, :not_found}
      end
    end

    binding_calls = :atomics.new(1, [])
    :persistent_term.put({MissingBindingSalix, :calls}, binding_calls)

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, MissingBindingSalix)

    on_exit(fn ->
      :persistent_term.erase({MissingBindingSalix, :calls})

      case prev_salix do
        nil -> SystemsRuntime.delete_env(:comma_core, :salix_client)
        val -> SystemsRuntime.put_env(:comma_core, :salix_client, val)
      end
    end)

    handler_id = "status-single-enqueue-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    oban_inserts = :atomics.new(1, [])

    :telemetry.attach(
      handler_id,
      [:comma, :repo, :query],
      fn _event, _meas, meta, counter ->
        if is_binary(meta[:query]) and String.contains?(meta[:query], "oban_jobs") and
             String.contains?(meta[:query], "INSERT") do
          :atomics.add(counter, 1, 1)
        end
      end,
      oban_inserts
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, %{status: "ready", provisioned: true, agent_access: false}} =
             Comma.Synchronicity.status(user_id, workspace_id: ws.id)

    assert :atomics.get(binding_calls, 1) == 1
    assert :atomics.get(oban_inserts, 1) == 1
  end

  test "ensure_enqueued deduplicates executing jobs while Oban snooze and Postgres CAS prevent cross-replica stale overwrites" do
    configure()
    user_id = workspace("net-race-0")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: "org-race-0",
        sync_network_id: "net-race-0"
      ]
    )

    defmodule CrossReplicaClientStub do
      @behaviour Comma.Synchronicity.Client

      def configure(cfg), do: :persistent_term.put({__MODULE__, :cfg}, cfg)
      def clear, do: :persistent_term.erase({__MODULE__, :cfg})

      @impl true
      def provision_workspace(_workspace_id, _name, _owner) do
        cfg = :persistent_term.get({__MODULE__, :cfg})
        call_no = :atomics.add_get(cfg.provision_calls, 1, 1)

        SystemsRuntime.Proc.send(
          cfg.test_pid,
          {:provision_entered, call_no, SystemsRuntime.Proc.self()}
        )

        if call_no == 1 do
          # Replica A holds a stale response from before the org rebuild.
          receive do
            :release_replica_a -> :ok
          end

          {:ok,
           %{
             sync_org_id: "org-stale-A",
             sync_org_slug: "comma-stale-a",
             sync_network_id: "net-stale-A",
             sync_user_id: "su",
             created: false
           }}
        else
          # Replica B fetches the fresh rebuilt org.
          {:ok,
           %{
             sync_org_id: "org-fresh-B",
             sync_org_slug: "comma-fresh-b",
             sync_network_id: "net-fresh-B",
             sync_user_id: "su",
             created: true
           }}
        end
      end

      @impl true
      def enroll_device(_workspace_id, _nk, _label, _owner), do: {:error, :not_provisioned}

      @impl true
      def mint_api_key(_workspace_id, _owner, _name) do
        cfg = :persistent_term.get({__MODULE__, :cfg})
        seq = :atomics.add_get(cfg.mint_calls, 1, 1)
        ws_now = Repo.get!(Workspace, cfg.workspace_id)

        if cfg[:pause_mint_on_seq] == seq do
          SystemsRuntime.Proc.send(cfg.test_pid, {:mint_entered, seq, SystemsRuntime.Proc.self()})

          receive do
            :release_mint -> :ok
          end
        end

        {:ok,
         %{
           key_id: "race-key-#{seq}",
           token: "synch_race_#{seq}",
           prefix: "synch_race_#{seq}",
           org_id: ws_now.sync_org_id,
           org_slug:
             if(ws_now.sync_org_id == "org-fresh-B", do: "comma-fresh-b", else: "comma-stale-a"),
           network: "default",
           expires_at: 0
         }}
      end

      @impl true
      def revoke_api_key(_workspace_id, key_id) do
        cfg = :persistent_term.get({__MODULE__, :cfg})
        SystemsRuntime.Proc.send(cfg.test_pid, {:revoked_orphan, key_id})
        :ok
      end
    end

    provision_calls = :atomics.new(1, [])
    mint_calls = :atomics.new(1, [])

    CrossReplicaClientStub.configure(%{
      test_pid: SystemsRuntime.Proc.self(),
      workspace_id: ws.id,
      provision_calls: provision_calls,
      mint_calls: mint_calls,
      pause_mint_on_seq: 2
    })

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)
    SystemsRuntime.put_env(:comma_core, :synchronicity_client, CrossReplicaClientStub)

    on_exit(fn ->
      CrossReplicaClientStub.clear()
      SelfHealSalixStub.clear()

      case prev_salix do
        nil -> SystemsRuntime.delete_env(:comma_core, :salix_client)
        val -> SystemsRuntime.put_env(:comma_core, :salix_client, val)
      end
    end)

    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "http://sync.test",
        "org_slug" => "comma-race-0",
        "sync_org_id" => "org-race-0",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_initial",
        "api_key_id" => "key-initial",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    # 1) Insert Job A in "executing" state: read-path ensure_enqueued/1 deduplicates it,
    #    while request_reprovision inserts ONE bounded recheck Job B that snoozes until A ends.
    {:ok, job_a} =
      Repo.insert(
        Comma.Workers.SynchronicityProvision.new(
          %{"workspace_id" => ws.id},
          state: "executing"
        )
      )

    assert {:ok, %Oban.Job{conflict?: true, state: "executing"}} =
             Comma.Synchronicity.ensure_enqueued(Repo.get!(Workspace, ws.id))

    assert {:error, :not_provisioned} =
             Comma.Synchronicity.enroll_device(user_id, "nk-race", "laptop")

    assert {:ok, %Oban.Job{conflict?: true}} =
             Comma.Synchronicity.request_reprovision(Repo.get!(Workspace, ws.id))

    assert [recheck_job] =
             Repo.all(
               from(j in Oban.Job,
                 where:
                   j.worker == "Comma.Workers.SynchronicityProvision" and
                     j.state == "available"
               )
             )
             |> Enum.filter(&(&1.args["workspace_id"] == ws.id))

    assert recheck_job.args["recheck"] == true
    assert {:snooze, 1} = Comma.Workers.SynchronicityProvision.perform(recheck_job)
    assert :atomics.get(provision_calls, 1) == 0

    # 2) Cross-replica interleaving: Replica A starts provision_workspace with snapshot org-race-0
    #    and pauses before persisting; meanwhile Replica B completes Job B (writing org-fresh-B
    #    and race-key-1). When Replica A resumes, Postgres CAS rejects A's stale overwrite!
    task_a =
      Task.async(fn ->
        Comma.Synchronicity.provision_workspace(Repo.get!(Workspace, ws.id))
      end)

    replica_a_pid =
      receive do
        {:provision_entered, 1, pid} -> pid
      end

    # Detach local singleflight (simulating Replica B on a separate node) and complete Job A's row.
    Comma.Synchronicity.Singleflight.invalidate({:provision_workspace, ws.id})

    Repo.update_all(
      from(j in Oban.Job, where: j.id == ^job_a.id),
      set: [state: "completed"]
    )

    assert :ok = Comma.Workers.SynchronicityProvision.perform(recheck_job)

    receive do
      {:provision_entered, 2, _pid} -> :ok
    end

    assert Repo.get!(Workspace, ws.id).sync_org_id == "org-fresh-B"
    assert {:ok, b_binding} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
    assert b_binding["sync_org_id"] == "org-fresh-B"
    assert b_binding["api_key"] == "synch_race_1"

    # Now resume Replica A: its CAS update_all matches 0 rows -> returns concurrent_workspace_update
    # without rolling back Workspace to org-stale-A or invalidating Replica B's fresh binding!
    SystemsRuntime.Proc.send(replica_a_pid, :release_replica_a)

    assert {:error, {:retryable, :concurrent_workspace_update}} = Task.await(task_a, :infinity)
    assert Repo.get!(Workspace, ws.id).sync_org_id == "org-fresh-B"
    assert {:ok, still_b} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
    assert still_b["sync_org_id"] == "org-fresh-B"
    assert still_b["api_key"] == "synch_race_1"

    # 3) ensure_agent_key rejects stale `provisioned` map whose org/network no longer matches DB.
    assert {:error, {:retryable, :concurrent_workspace_update}} =
             Comma.Synchronicity.ensure_agent_key(Repo.get!(Workspace, ws.id), %{
               sync_org_id: "org-stale-A",
               sync_network_id: "net-stale-A",
               sync_org_slug: "comma-stale-a"
             })

    # 4) If workspace org changes mid-mint before put_drive_binding, the orphan key is revoked
    #    and concurrent_workspace_update is returned without overwriting the binding.
    SelfHealSalixStub.reset(%{
      group_id => Map.put(still_b, "api_key", "")
    })

    mint_task =
      Task.async(fn ->
        Comma.Synchronicity.ensure_agent_key(Repo.get!(Workspace, ws.id), %{
          sync_org_id: "org-fresh-B",
          sync_network_id: "net-fresh-B",
          sync_org_slug: "comma-fresh-b"
        })
      end)

    mint_pid =
      receive do
        {:mint_entered, 2, pid} -> pid
      end

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [sync_org_id: "org-newer-C", sync_network_id: "net-newer-C"]
    )

    SystemsRuntime.Proc.send(mint_pid, :release_mint)

    assert {:error, {:retryable, :concurrent_workspace_update}} =
             Task.await(mint_task, :infinity)

    assert_received {:revoked_orphan, "race-key-2"}
  end

  test "Singleflight cancels late :join after :call_timeout so a live caller never becomes a ghost leader" do
    alias Comma.Synchronicity.Singleflight

    test_pid = SystemsRuntime.Proc.self()
    sf = start_supervised!({Singleflight, name: :sf_cancel_join_test})
    key = {:ghost_leader, SystemsRuntime.Proc.unique_integer([:positive])}

    # Suspend coordinator so caller's :join call times out while the caller STAYS ALIVE
    # (modeling a long-lived Bandit keep-alive connection process).
    :sys.suspend(sf)

    live_caller =
      Task.async(fn ->
        res = Singleflight.run(key, fn -> {:ok, :should_not_run} end, server: sf, timeout_ms: 5)
        SystemsRuntime.Proc.send(test_pid, {:caller_timed_out, res})

        receive do
          :exit_caller -> :ok
        end
      end)

    assert_timed_out =
      SystemsClock.vreceive do
        {:caller_timed_out, res} -> res
      after
        100 -> flunk("expected live_caller to time out on suspended Singleflight")
      end

    assert {:error, {:retryable, :singleflight_timeout}} = assert_timed_out
    assert Process.alive?(live_caller.pid)

    # Resume coordinator while live_caller is STILL ALIVE: it processes the queued :join
    # followed immediately by :cancel_join (BEAM FIFO guarantee), leaving zero ghost flights
    # so a new caller succeeds cleanly as leader.
    :sys.resume(sf)
    state = :sys.get_state(sf)
    assert Process.alive?(live_caller.pid)
    assert state.active == %{}
    assert state.flights == %{}

    assert {:ok, :fresh_leader} =
             Singleflight.run(key, fn -> {:ok, :fresh_leader} end, server: sf, timeout_ms: 500)

    SystemsRuntime.Proc.send(live_caller.pid, :exit_caller)
    assert :ok = Task.await(live_caller, :infinity)
  end

  test "rolling-upgrade nil sync_org_id, mismatched sync_org_id in status/2, and CAS read-path auth failure self-heal" do
    configure()
    user_id = workspace("net-roll-1")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: "org-roll-1",
        sync_network_id: "net-roll-1"
      ]
    )

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)
    SystemsRuntime.put_env(:comma_core, :synchronicity_client, SelfHealClientStub)

    on_exit(fn ->
      SelfHealClientStub.clear()
      SelfHealSalixStub.clear()

      case prev_salix do
        nil -> SystemsRuntime.delete_env(:comma_core, :salix_client)
        val -> SystemsRuntime.put_env(:comma_core, :salix_client, val)
      end
    end)

    # 1) Rolling-upgrade legacy binding (sync_org_id absent): status/2 stays steady-state
    # ready without enqueueing, while ensure_agent_key(ws, provisioned) re-mints and backfills sync_org_id.
    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "http://sync.test",
        "org_slug" => "comma-roll-slug",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_legacy_key",
        "api_key_id" => "key-legacy-1",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    assert {:ok,
            %{
              status: "ready",
              provisioned: true,
              agent_access: true,
              org_slug: "comma-roll-slug"
            }} =
             Comma.Synchronicity.status(user_id, workspace_id: ws.id)

    assert Repo.all(
             from(j in Oban.Job,
               where: j.worker == "Comma.Workers.SynchronicityProvision"
             )
           )
           |> Enum.filter(&(&1.args["workspace_id"] == ws.id)) == []

    mint_calls = :atomics.new(1, [])

    SelfHealClientStub.configure(%{
      mint_calls: mint_calls,
      notify_pid: SystemsRuntime.Proc.self(),
      sync_org_id: "org-roll-1",
      sync_org_slug: "comma-roll-slug",
      sync_network_id: "net-roll-1"
    })

    ws_loaded = Repo.get!(Workspace, ws.id)

    assert {:ok, :minted} =
             Comma.Synchronicity.ensure_agent_key(ws_loaded, %{
               sync_org_id: "org-roll-1",
               sync_org_slug: "comma-roll-slug"
             })

    assert :atomics.get(mint_calls, 1) == 1
    assert {:ok, backfilled} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
    assert backfilled["sync_org_id"] == "org-roll-1"

    # 2) Non-nil mismatched sync_org_id on enabled Comma binding -> status/2 reports
    # agent_access: false, hides stale org_slug (nil), and enqueues self-heal.
    SelfHealSalixStub.reset(%{
      group_id => Map.put(backfilled, "sync_org_id", "org-old-mismatch")
    })

    assert {:ok, %{status: "ready", provisioned: true, agent_access: false, org_slug: nil}} =
             Comma.Synchronicity.status(user_id, workspace_id: ws.id)

    assert Repo.all(
             from(j in Oban.Job,
               where: j.worker == "Comma.Workers.SynchronicityProvision"
             )
           )
           |> Enum.any?(&(&1.args["workspace_id"] == ws.id))

    # Clear jobs before testing read-path :auth self-heal.
    Repo.delete_all(
      from(j in Oban.Job, where: j.worker == "Comma.Workers.SynchronicityProvision")
    )

    # 3) Concurrent read-path {:error, :auth} with if_api_key CAS:
    #    - Request 1 with token-A invalidates token-A and enqueues reprovisioning.
    #    - Request 2 arriving right after invalidation (binding api_key is "") dedupes via
    #      ensure_enqueued without spawning a redundant recheck job against an executing job.
    #    - After background self-heal rotates to token-B, a late 401 carrying old token-A
    #      leaves token-B untouched and does NOT enqueue or retire key-B!
    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "http://sync.test",
        "org_slug" => "comma-roll-slug",
        "sync_org_id" => "org-roll-1",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_token_A",
        "api_key_id" => "key-A",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    assert {:ok, %Oban.Job{} = first_job} =
             Comma.Synchronicity.handle_drive_auth_failure_for_group(group_id, "synch_token_A")

    assert {:ok, after_auth_fail} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    assert after_auth_fail["api_key"] == ""
    assert after_auth_fail["api_key_id"] == ""
    assert "key-A" in after_auth_fail["retired_key_ids"]

    # Mark job as executing; a second 401 with token-A sees api_key == "" -> ensure_enqueued
    # deduplicates against executing (no extra recheck job inserted).
    Repo.update_all(from(j in Oban.Job, where: j.id == ^first_job.id), set: [state: "executing"])

    assert {:ok, %Oban.Job{conflict?: true, state: "executing"}} =
             Comma.Synchronicity.handle_drive_auth_failure_for_group(group_id, "synch_token_A")

    assert Repo.all(
             from(j in Oban.Job,
               where:
                 j.worker == "Comma.Workers.SynchronicityProvision" and j.state == "available"
             )
           )
           |> Enum.filter(&(&1.args["workspace_id"] == ws.id)) == []

    # Background self-heal installs token-B and completes.
    Repo.delete_all(
      from(j in Oban.Job, where: j.worker == "Comma.Workers.SynchronicityProvision")
    )

    fresh_b = %{
      "base_url" => "http://sync.test",
      "org_slug" => "comma-roll-slug",
      "sync_org_id" => "org-roll-1",
      "network" => "default",
      "space" => "comma-drive",
      "api_key" => "synch_token_B",
      "api_key_id" => "key-B",
      "retired_key_ids" => [],
      "source" => "comma",
      "enabled" => true
    }

    SelfHealSalixStub.reset(%{group_id => fresh_b})

    # Late 401 carrying old token-A MUST skip completely without touching token-B or enqueueing.
    assert {:ok, :skipped} =
             Comma.Synchronicity.handle_drive_auth_failure_for_group(group_id, "synch_token_A")

    assert {:ok, ^fresh_b} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    assert Repo.all(
             from(j in Oban.Job,
               where: j.worker == "Comma.Workers.SynchronicityProvision"
             )
           )
           |> Enum.filter(&(&1.args["workspace_id"] == ws.id)) == []

    # 4) Manual and disabled bindings are NEVER modified on read-path {:error, :auth}.
    manual = %{
      "base_url" => "http://custom.sync.test",
      "org_slug" => "operator-org",
      "network" => "default",
      "space" => "comma-drive",
      "api_key" => "synch_manual_secret",
      "api_key_id" => "key-manual",
      "retired_key_ids" => [],
      "source" => "manual",
      "enabled" => true
    }

    SelfHealSalixStub.reset(%{group_id => manual})

    assert {:ok, :skipped} =
             Comma.Synchronicity.handle_drive_auth_failure_for_group(
               group_id,
               "synch_manual_secret"
             )

    assert {:ok, ^manual} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    disabled = %{
      "base_url" => "http://sync.test",
      "org_slug" => "comma-disabled",
      "sync_org_id" => "org-roll-1",
      "network" => "default",
      "space" => "comma-drive",
      "api_key" => "synch_disabled_secret",
      "api_key_id" => "key-disabled",
      "retired_key_ids" => [],
      "source" => "comma",
      "enabled" => false
    }

    SelfHealSalixStub.reset(%{group_id => disabled})

    assert {:ok, :skipped} =
             Comma.Synchronicity.handle_drive_auth_failure_for_group(
               group_id,
               "synch_disabled_secret"
             )

    assert {:ok, ^disabled} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
  end

  test "OperationLifeline rescues orphaned SynchronicityProvision jobs and earlier_executing_job? respects lease cutoff" do
    configure()
    user_id = workspace("net-orphan-1")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    expected_org_id = "org-" <> ws.id
    expected_net_id = "net-" <> ws.id

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: expected_org_id,
        sync_network_id: expected_net_id
      ]
    )

    Repo.delete_all(
      from(j in Oban.Job, where: j.worker == "Comma.Workers.SynchronicityProvision")
    )

    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "https://sync.test",
        "org_slug" => "comma-orphan",
        "sync_org_id" => expected_org_id,
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_orphan_key",
        "api_key_id" => "key-orphan",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)

    on_exit(fn ->
      :persistent_term.erase({SelfHealSalixStub, :bindings})

      case prev_salix do
        nil -> SystemsRuntime.delete_env(:comma_core, :salix_client)
        val -> SystemsRuntime.put_env(:comma_core, :salix_client, val)
      end
    end)

    # 1) Recent executing earlier job still snoozes a later recheck job.
    recent_at = DateTime.add(SystemsClock.utc_now(), -5_000, :millisecond)

    {:ok, recent_job} =
      Repo.insert(
        Comma.Workers.SynchronicityProvision.new(
          %{"workspace_id" => ws.id},
          state: "executing",
          attempted_at: recent_at
        )
      )

    {:ok, recheck_job} =
      Repo.insert(
        Comma.Workers.SynchronicityProvision.new(
          %{"workspace_id" => ws.id, "recheck" => true},
          state: "available"
        )
      )

    assert {:snooze, 1} = Comma.Workers.SynchronicityProvision.perform(recheck_job)

    # 2) Once the earlier job exceeds the lease cutoff (300_000 ms), it no longer blocks
    # the recheck job, and OperationLifeline.rescue_drive_jobs/3 rescues it to "available"
    # with max_attempts bumped above attempt.
    stale_at = DateTime.add(SystemsClock.utc_now(), -400_000, :millisecond)

    Repo.update_all(
      from(j in Oban.Job, where: j.id == ^recent_job.id),
      set: [attempted_at: stale_at, attempt: 12, max_attempts: 12]
    )

    assert :ok = Comma.Workers.SynchronicityProvision.perform(recheck_job)

    {1, [rescued]} =
      Comma.ObanPlugins.OperationLifeline.rescue_drive_jobs(
        Oban.config(Comma.Oban),
        300_000,
        100
      )

    assert rescued.id == recent_job.id
    assert rescued.state == "available"
    assert rescued.max_attempts == 13
  end

  test "row-lock snapshot CAS rejects post-check binding overwrite, late B invalidation over C, and legacy key pre-persist invalidation" do
    configure()
    user_id = workspace("net-snap-1")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: "org-snap-A",
        sync_network_id: "net-snap-A"
      ]
    )

    defmodule SnapshotRaceClient do
      @behaviour Comma.Synchronicity.Client

      def configure(state), do: :persistent_term.put({__MODULE__, :state}, state)
      def clear, do: :persistent_term.erase({__MODULE__, :state})

      @impl true
      def provision_workspace(_ws_id, _name, _owner) do
        state = :persistent_term.get({__MODULE__, :state})
        if fun = state[:on_provision], do: fun.()
        state.provision_resp
      end

      @impl true
      def enroll_device(_ws_id, _nk, _label, _owner), do: {:error, :unused}

      @impl true
      def mint_api_key(_ws_id, _owner, _name) do
        %{mint_resp: resp} = :persistent_term.get({__MODULE__, :state})
        resp
      end

      @impl true
      def revoke_api_key(_ws_id, key_id) do
        %{test_pid: pid} = :persistent_term.get({__MODULE__, :state})
        SystemsRuntime.Proc.send(pid, {:revoked_key, key_id})
        :ok
      end
    end

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)
    SystemsRuntime.put_env(:comma_core, :synchronicity_client, SnapshotRaceClient)

    on_exit(fn ->
      SelfHealSalixStub.clear_put_hook()
      :persistent_term.erase({SelfHealSalixStub, :bindings})
      SnapshotRaceClient.clear()

      case prev_salix do
        nil -> SystemsRuntime.delete_env(:comma_core, :salix_client)
        val -> SystemsRuntime.put_env(:comma_core, :salix_client, val)
      end
    end)

    test_pid = SystemsRuntime.Proc.self()

    # 1) rotate_agent_key reads snapshot key-A; AFTER workspace_matches_org? passes and right
    # BEFORE put_drive_binding runs, a concurrent writer installs key-B on the same org.
    # Row-lock snapshot CAS MUST reject the stale writer, revoke its orphan key, and preserve key-B!
    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "http://sync.test",
        "org_slug" => "comma-snap-a",
        "sync_org_id" => "org-snap-A",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_key_A",
        "api_key_id" => "key-A",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    SnapshotRaceClient.configure(%{
      test_pid: test_pid,
      provision_resp: {:ok, %{sync_org_id: "org-snap-A", sync_network_id: "net-snap-A"}},
      mint_resp:
        {:ok,
         %{
           token: "synch_orphan_rotate",
           key_id: "key-orphan-rotate",
           org_slug: "comma-snap-a",
           org_id: "org-snap-A",
           network: "default"
         }}
    })

    SelfHealSalixStub.set_put_hook(fn gid, attrs ->
      if attrs["api_key_id"] == "key-orphan-rotate" do
        SelfHealSalixStub.clear_put_hook()

        SelfHealSalixStub.reset(%{
          gid => %{
            "base_url" => "http://sync.test",
            "org_slug" => "comma-snap-a",
            "sync_org_id" => "org-snap-A",
            "network" => "default",
            "space" => "comma-drive",
            "api_key" => "synch_winner_B",
            "api_key_id" => "key-winner-B",
            "retired_key_ids" => [],
            "source" => "comma",
            "enabled" => true
          }
        })
      end
    end)

    assert {:error, {:retryable, :concurrent_workspace_update}} =
             Comma.Synchronicity.rotate_agent_key(ws.id)

    assert_received {:revoked_key, "key-orphan-rotate"}

    assert {:ok,
            %{
              "api_key" => "synch_winner_B",
              "api_key_id" => "key-winner-B",
              "retired_key_ids" => []
            }} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    # 2) Late B invalidation must NOT clear a binding that already moved to org-C
    #    after another replica advanced workspaces + binding to org-C mid-flight.
    SnapshotRaceClient.configure(%{
      test_pid: test_pid,
      on_provision: fn ->
        Repo.update_all(
          from(w in Workspace, where: w.id == ^ws.id),
          set: [sync_org_id: "org-snap-C", sync_network_id: "net-snap-C"]
        )

        SelfHealSalixStub.reset(%{
          group_id => %{
            "base_url" => "https://sync.test",
            "org_slug" => "comma-snap-c",
            "sync_org_id" => "org-snap-C",
            "network" => "default",
            "space" => "comma-drive",
            "api_key" => "synch_key_C",
            "api_key_id" => "key-C",
            "retired_key_ids" => [],
            "source" => "comma",
            "enabled" => true
          }
        })
      end,
      provision_resp:
        {:ok,
         %{
           sync_org_id: "org-snap-B",
           sync_network_id: "net-snap-B",
           sync_org_slug: "comma-snap-b"
         }},
      mint_resp: {:error, :unused}
    })

    assert {:error, {:retryable, :concurrent_workspace_update}} =
             Comma.Synchronicity.provision_workspace(Repo.get!(Workspace, ws.id))

    assert {:ok, %{"api_key" => "synch_key_C", "sync_org_id" => "org-snap-C"}} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    # 2b) Same-target A -> B: if the binding already carries a valid key for org-snap-B + slug-B,
    #     provision_workspace(A -> B) preserves that valid key instead of clearing it.
    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [sync_org_id: "org-snap-A", sync_network_id: "net-snap-A"]
    )

    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "https://sync.test",
        "org_slug" => "comma-snap-b",
        "sync_org_id" => "org-snap-B",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_valid_B",
        "api_key_id" => "key-valid-B",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    SnapshotRaceClient.configure(%{
      test_pid: test_pid,
      provision_resp:
        {:ok,
         %{
           sync_org_id: "org-snap-B",
           sync_network_id: "net-snap-B",
           sync_org_slug: "comma-snap-b"
         }},
      mint_resp: {:error, :unused}
    })

    assert {:ok, %{sync_org_id: "org-snap-B"}} =
             Comma.Synchronicity.provision_workspace(Repo.get!(Workspace, ws.id))

    assert {:ok, %{"api_key" => "synch_valid_B", "api_key_id" => "key-valid-B"}} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    # 2c) Crash recovery: A -> B invalidated binding to empty B then crashed before updating
    #     workspaces (still A); control plane then moved to C -> converges cleanly to C.
    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [sync_org_id: "org-snap-A", sync_network_id: "net-snap-A"]
    )

    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "https://sync.test",
        "org_slug" => "comma-snap-b",
        "sync_org_id" => "org-snap-B",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "",
        "api_key_id" => "",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    SnapshotRaceClient.configure(%{
      test_pid: test_pid,
      provision_resp:
        {:ok,
         %{
           sync_org_id: "org-snap-C",
           sync_network_id: "net-snap-C",
           sync_org_slug: "comma-snap-c"
         }},
      mint_resp: {:error, :unused}
    })

    assert {:ok, %{sync_org_id: "org-snap-C"}} =
             Comma.Synchronicity.provision_workspace(Repo.get!(Workspace, ws.id))

    assert Repo.get!(Workspace, ws.id).sync_org_id == "org-snap-C"

    assert {:ok, %{"api_key" => "", "sync_org_id" => "org-snap-C"}} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    # 2d) Workspace already at B while binding still holds stale A -> converges by invalidating A.
    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [sync_org_id: "org-snap-B", sync_network_id: "net-snap-B"]
    )

    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "https://sync.test",
        "org_slug" => "comma-snap-a",
        "sync_org_id" => "org-snap-A",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_stale_A",
        "api_key_id" => "key-stale-A",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    SnapshotRaceClient.configure(%{
      test_pid: test_pid,
      provision_resp:
        {:ok,
         %{
           sync_org_id: "org-snap-B",
           sync_network_id: "net-snap-B",
           sync_org_slug: "comma-snap-b"
         }},
      mint_resp: {:error, :unused}
    })

    assert {:ok, %{sync_org_id: "org-snap-B"}} =
             Comma.Synchronicity.provision_workspace(Repo.get!(Workspace, ws.id))

    assert {:ok,
            %{
              "api_key" => "",
              "sync_org_id" => "org-snap-B",
              "retired_key_ids" => ["key-stale-A"]
            }} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    # 3) Write-side ordering: on org rebuild with a legacy binding (sync_org_id == ""),
    # provision_workspace invalidates the legacy binding BEFORE persist_sync_ids so even if
    # persist_sync_ids fails or before ensure_agent_key runs, the old key is cleared and
    # status/2 immediately hides the stale org_slug.
    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [sync_org_id: "org-snap-A", sync_network_id: "net-snap-A"]
    )

    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "https://sync.test",
        "org_slug" => "comma-legacy-old",
        "sync_org_id" => "",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_legacy_A",
        "api_key_id" => "key-legacy-A",
        "retired_key_ids" => [],
        "source" => "comma",
        "enabled" => true
      }
    })

    SelfHealSalixStub.set_put_hook(fn _gid, attrs ->
      if attrs["invalidate_comma_key"] == true do
        # At the moment invalidation writes to Salix, workspaces MUST still hold old org-snap-A!
        assert Repo.get!(Workspace, ws.id).sync_org_id == "org-snap-A"
        SelfHealSalixStub.clear_put_hook()
      end
    end)

    assert {:ok, %{sync_org_id: "org-snap-B"}} =
             Comma.Synchronicity.provision_workspace(Repo.get!(Workspace, ws.id))

    assert Repo.get!(Workspace, ws.id).sync_org_id == "org-snap-B"

    assert {:ok,
            %{
              "api_key" => "",
              "api_key_id" => "",
              "sync_org_id" => "org-snap-B",
              "retired_key_ids" => ["key-legacy-A"]
            }} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    assert {:ok, %{agent_access: false, org_slug: nil}} =
             Comma.Synchronicity.status(user_id, workspace_id: ws.id)

    # 4) mint_api_key returning nil or blank org_id MUST revoke the orphan key, return
    #    {:error, {:invalid, :malformed_success_body}}, and NOT write to drive_bindings.
    for bad_org_id <- [nil, "   "] do
      SelfHealSalixStub.reset(%{})

      SnapshotRaceClient.configure(%{
        test_pid: test_pid,
        provision_resp: {:ok, %{sync_org_id: "org-snap-B", sync_network_id: "net-snap-B"}},
        mint_resp:
          {:ok,
           %{
             token: "synch_no_org",
             key_id: "key-no-org",
             org_slug: "comma-snap-b",
             org_id: bad_org_id,
             network: "default"
           }}
      })

      assert {:error, {:invalid, :malformed_success_body}} =
               Comma.Synchronicity.ensure_agent_key(Repo.get!(Workspace, ws.id), %{
                 sync_org_id: "org-snap-B",
                 sync_network_id: "net-snap-B",
                 sync_org_slug: "comma-snap-b"
               })

      assert_received {:revoked_key, "key-no-org"}

      assert {:error, :not_found} =
               SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
    end

    # 5) validate_group_binding_org/2 rejects mismatched non-blank sync_org_id & enqueues job,
    # while allowing blank sync_org_id (rolling upgrade) and matching sync_org_id.
    Repo.delete_all(
      from(j in Oban.Job, where: j.worker == "Comma.Workers.SynchronicityProvision")
    )

    assert :ok = Comma.Synchronicity.validate_group_binding_org(group_id, "")
    assert :ok = Comma.Synchronicity.validate_group_binding_org(group_id, "org-snap-B")

    assert {:error, :not_configured} =
             Comma.Synchronicity.validate_group_binding_org(group_id, "org-snap-A")

    assert Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "Comma.Workers.SynchronicityProvision" and
                   fragment("?->>'workspace_id' = ?", j.args, ^ws.id)
             )
           )
  end

  test "SynchronicityProvision uses Oban.Worker timeout/1 and enforces in-process deadline without spawning an unlinked child" do
    configure()
    prev_claim = SystemsRuntime.get_env(:comma_core, :operation_claim_timeout_ms)
    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)

    defmodule DeadlineBudgetClient do
      @behaviour Comma.Synchronicity.Client

      @impl true
      def provision_workspace(_ws_id, _name, _owner) do
        %{test_pid: pid} = :persistent_term.get({__MODULE__, :cfg})
        SystemsRuntime.Proc.send(pid, {:provision_pid, SystemsRuntime.Proc.self()})
        SystemsClock.advance(120_000)

        {:ok,
         %{
           sync_org_id: "org-deadline-1",
           sync_network_id: "net-deadline-1",
           sync_org_slug: "comma-deadline-1"
         }}
      end

      @impl true
      def enroll_device(_ws_id, _nk, _label, _owner), do: {:error, :unused}

      @impl true
      def mint_api_key(_ws_id, _owner, _name) do
        %{test_pid: pid} = :persistent_term.get({__MODULE__, :cfg})
        SystemsRuntime.Proc.send(pid, :unexpected_mint_after_deadline)
        {:error, :unused}
      end

      @impl true
      def revoke_api_key(_ws_id, _key_id), do: :ok
    end

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, DeadlineBudgetClient)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)

    on_exit(fn ->
      if is_nil(prev_claim),
        do: SystemsRuntime.delete_env(:comma_core, :operation_claim_timeout_ms),
        else: SystemsRuntime.put_env(:comma_core, :operation_claim_timeout_ms, prev_claim)

      if is_nil(prev_salix),
        do: SystemsRuntime.delete_env(:comma_core, :salix_client),
        else: SystemsRuntime.put_env(:comma_core, :salix_client, prev_salix)

      :persistent_term.erase({DeadlineBudgetClient, :cfg})
      SelfHealSalixStub.clear()
    end)

    SystemsRuntime.delete_env(:comma_core, :operation_claim_timeout_ms)
    assert Comma.Workers.SynchronicityProvision.timeout(%Oban.Job{}) == 120_000

    SystemsRuntime.put_env(:comma_core, :operation_claim_timeout_ms, 10_000)
    assert Comma.Workers.SynchronicityProvision.timeout(%Oban.Job{}) == 5_000

    SystemsRuntime.delete_env(:comma_core, :operation_claim_timeout_ms)

    user_id = workspace("net-deadline-1")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: "org-deadline-1",
        sync_network_id: "net-deadline-1"
      ]
    )

    SelfHealSalixStub.reset(%{})
    test_pid = SystemsRuntime.Proc.self()
    :persistent_term.put({DeadlineBudgetClient, :cfg}, %{test_pid: test_pid})

    job =
      %Oban.Job{
        id: nil,
        args: %{"workspace_id" => ws.id}
      }

    assert {:error, :synchronicity_unavailable} =
             Comma.Workers.SynchronicityProvision.perform(job)

    assert_received {:provision_pid, ^test_pid}
    refute_received :unexpected_mint_after_deadline
  end

  test "settle_retired_keys rotates untried keys ahead of failing keys when 60s revoke budget expires" do
    configure()
    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)

    defmodule BudgetRotateRevokeClient do
      @behaviour Comma.Synchronicity.Client

      @impl true
      def provision_workspace(_ws, _name, _owner), do: {:error, :unused}
      @impl true
      def enroll_device(_ws, _nk, _label, _owner), do: {:error, :unused}
      @impl true
      def mint_api_key(_ws, _owner, _name), do: {:error, :unused}

      @impl true
      def revoke_api_key(_ws, key_id) do
        %{test_pid: pid, mode: mode} = :persistent_term.get({__MODULE__, :cfg})
        SystemsRuntime.Proc.send(pid, {:revoke_attempt, key_id})

        case {mode, key_id} do
          {:budget_exhaust, k} when k in ["key-fail-1", "key-fail-2", "key-fail-3"] ->
            SystemsClock.advance(20_000)
            {:error, {:retryable, :timeout}}

          {:next_pass, k} when k in ["key-untried-4", "key-concurrent-5"] ->
            :ok

          _ ->
            {:error, {:retryable, :timeout}}
        end
      end
    end

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, BudgetRotateRevokeClient)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)

    on_exit(fn ->
      if is_nil(prev_salix),
        do: SystemsRuntime.delete_env(:comma_core, :salix_client),
        else: SystemsRuntime.put_env(:comma_core, :salix_client, prev_salix)

      :persistent_term.erase({BudgetRotateRevokeClient, :cfg})
      SelfHealSalixStub.clear_put_hook()
      SelfHealSalixStub.clear()
    end)

    user_id = workspace("net-rot-1")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: "org-rot-1",
        sync_network_id: "net-rot-1"
      ]
    )

    ws = Repo.get!(Workspace, ws.id)
    test_pid = SystemsRuntime.Proc.self()

    SelfHealSalixStub.reset(%{
      group_id => %{
        "base_url" => "https://sync.test",
        "org_slug" => "comma-rot-1",
        "sync_org_id" => "org-rot-1",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_active",
        "api_key_id" => "key-active",
        "retired_key_ids" => ["key-fail-1", "key-fail-2", "key-fail-3", "key-untried-4"],
        "source" => "comma",
        "enabled" => true
      }
    })

    # Simulate a concurrent rotation appending key-concurrent-5 right before settle writes back.
    SelfHealSalixStub.set_put_hook(fn gid, attrs ->
      if is_list(attrs["defer_retired_key_ids"]) and attrs["defer_retired_key_ids"] != [] do
        SelfHealSalixStub.clear_put_hook()

        cur = Map.get(SelfHealSalixStub.all(), gid)

        updated =
          Map.update!(cur, "retired_key_ids", fn list -> list ++ ["key-concurrent-5"] end)

        SelfHealSalixStub.reset(Map.put(SelfHealSalixStub.all(), gid, updated))
      end
    end)

    :persistent_term.put({BudgetRotateRevokeClient, :cfg}, %{
      test_pid: test_pid,
      mode: :budget_exhaust
    })

    assert {:error,
            {:retryable,
             {:revoke_pending,
              %{
                key_ids: ["key-untried-4", "key-fail-1", "key-fail-2", "key-fail-3"],
                reason: {:retryable, :timeout}
              }}}} = Comma.Synchronicity.ensure_agent_key(ws)

    assert_received {:revoke_attempt, "key-fail-1"}
    assert_received {:revoke_attempt, "key-fail-2"}
    assert_received {:revoke_attempt, "key-fail-3"}
    refute_received {:revoke_attempt, "key-untried-4"}

    # Untried key-untried-4 and concurrently added key-concurrent-5 are now at the front!
    assert {:ok,
            %{
              "retired_key_ids" => [
                "key-untried-4",
                "key-concurrent-5",
                "key-fail-1",
                "key-fail-2",
                "key-fail-3"
              ]
            }} = SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})

    # Next retry attempts key-untried-4 and key-concurrent-5 FIRST and revokes both!
    :persistent_term.put({BudgetRotateRevokeClient, :cfg}, %{
      test_pid: test_pid,
      mode: :next_pass
    })

    assert {:error,
            {:retryable,
             {:revoke_pending, %{key_ids: ["key-fail-1", "key-fail-2", "key-fail-3"]}}}} =
             Comma.Synchronicity.ensure_agent_key(ws)

    assert_received {:revoke_attempt, "key-untried-4"}
    assert_received {:revoke_attempt, "key-concurrent-5"}

    assert {:ok, %{"retired_key_ids" => ["key-fail-1", "key-fail-2", "key-fail-3"]}} =
             SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
  end

  test "HTTP mint_api_key malformed 201 org_id variants trigger DELETE orphan revocation end-to-end" do
    prev_sync = SystemsRuntime.get_env(:comma_core, :synchronicity)
    prev_client = SystemsRuntime.get_env(:comma_core, :synchronicity_client)
    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)

    SystemsRuntime.put_env(:comma_core, :synchronicity,
      base_url: "https://sync.test",
      provisioning_secret: String.duplicate("x", 32),
      req_options: [plug: {Req.Test, Comma.Synchronicity.HTTP}]
    )

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, Comma.Synchronicity.HTTP)
    SystemsRuntime.put_env(:comma_core, :salix_client, SelfHealSalixStub)

    on_exit(fn ->
      if is_nil(prev_sync),
        do: SystemsRuntime.delete_env(:comma_core, :synchronicity),
        else: SystemsRuntime.put_env(:comma_core, :synchronicity, prev_sync)

      if is_nil(prev_client),
        do: SystemsRuntime.delete_env(:comma_core, :synchronicity_client),
        else: SystemsRuntime.put_env(:comma_core, :synchronicity_client, prev_client)

      if is_nil(prev_salix),
        do: SystemsRuntime.delete_env(:comma_core, :salix_client),
        else: SystemsRuntime.put_env(:comma_core, :salix_client, prev_salix)

      SelfHealSalixStub.clear()
    end)

    user_id = workspace("net-http-malformed")
    ws = Repo.one!(from(w in Workspace, where: w.owner_user_id == ^user_id, limit: 1))
    group_id = ws.salix_group_id || unique("grp")

    Repo.update_all(
      from(w in Workspace, where: w.id == ^ws.id),
      set: [
        status: "active",
        salix_group_id: group_id,
        sync_org_id: "org-http-malformed",
        sync_network_id: "net-http-malformed"
      ]
    )

    ws = Repo.get!(Workspace, ws.id)
    test_pid = SystemsRuntime.Proc.self()

    base_result = %{
      "key_id" => "key-orphan-http",
      "token" => "synch_orphan_http",
      "prefix" => "synch_or",
      "org_id" => "org-http-malformed",
      "org_slug" => "comma-http",
      "network" => "default",
      "expires_at" => 0
    }

    cases = [
      {"numeric org_id", Map.put(base_result, "org_id", 123)},
      {"missing org_id", Map.delete(base_result, "org_id")},
      {"nil org_id", Map.put(base_result, "org_id", nil)},
      {"blank org_id", Map.put(base_result, "org_id", "   ")},
      {"numeric network", Map.put(base_result, "network", 123)},
      {"nil prefix", Map.put(base_result, "prefix", nil)},
      {"negative expires_at", Map.put(base_result, "expires_at", -1)}
    ]

    for {label, payload} <- cases do
      SelfHealSalixStub.reset(%{})
      key_id = "key-orphan-" <> String.replace(label, " ", "-")
      result_payload = Map.put(payload, "key_id", key_id)

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        cond do
          conn.method == "POST" and String.ends_with?(conn.request_path, "/api-keys") ->
            conn
            |> Plug.Conn.put_status(201)
            |> Req.Test.json(%{"result" => result_payload})

          conn.method == "DELETE" and String.ends_with?(conn.request_path, "/api-keys/" <> key_id) ->
            SystemsRuntime.Proc.send(test_pid, {:http_revoked, key_id})
            Req.Test.json(conn, %{"ok" => true})

          true ->
            flunk("unexpected request #{conn.method} #{conn.request_path}")
        end
      end)

      assert {:error, {:invalid, :malformed_success_body}} =
               Comma.Synchronicity.ensure_agent_key(ws, %{
                 sync_org_id: "org-http-malformed",
                 sync_network_id: "net-http-malformed",
                 sync_org_slug: "comma-http"
               })

      assert_received {:http_revoked, ^key_id}

      assert {:error, :not_found} =
               SelfHealSalixStub.drive_binding(%{"default_group_id" => group_id})
    end
  end
end
