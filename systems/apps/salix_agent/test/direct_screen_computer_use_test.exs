defmodule SalixAgent.DirectScreenComputerUseTest do
  use SystemsClock.Case, async: false
  require SystemsRuntime.Proc

  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{
    DirectScreenComputerUse,
    Fleet,
    InternalSession,
    InternalSessionFleet,
    InternalSessionStore
  }

  alias SalixAgent.LLM.Mock
  alias SalixStore.S3

  @target %{device_id: "device-mac", environment_id: "mac-env"}

  defmodule FakeDirectScreenDaemon do
    @moduledoc false
    use SystemsRuntime.Server

    def start_link(opts \\ []), do: SystemsRuntime.Server.start_link(__MODULE__, opts)

    def set_offline(pid, offline?),
      do: SystemsRuntime.Server.call(pid, {:set_offline, offline?})

    def state(pid), do: SystemsRuntime.Server.call(pid, :state)

    def dispatch(pid, agent_id, _target, payload),
      do: SystemsRuntime.Server.call(pid, {:dispatch, agent_id, payload})

    @impl true
    def init(_opts) do
      {:ok, %{active_owner: nil, closed_uuids: MapSet.new(), offline?: false, history: []}}
    end

    @impl true
    def handle_call({:set_offline, offline?}, _from, state) do
      {:reply, :ok, %{state | offline?: offline?}}
    end

    def handle_call(:state, _from, state), do: {:reply, state, state}

    def handle_call({:dispatch, _agent_id, _payload}, _from, %{offline?: true} = state) do
      {:reply, {:error, :offline}, state}
    end

    def handle_call({:dispatch, agent_id, %{"action" => action} = payload}, _from, state) do
      scope = Map.get(payload, "session_scope")
      owner = if is_binary(scope) and scope != "", do: "#{agent_id}:#{scope}", else: agent_id
      state = %{state | history: state.history ++ [{action, owner}]}

      cond do
        action in ["end", "stop"] ->
          closed =
            if fenced_uuid?(owner),
              do: MapSet.put(state.closed_uuids, owner),
              else: state.closed_uuids

          cond do
            state.active_owner == nil ->
              {:reply, {:ok, %{"ok" => true, "message" => "no active session"}},
               %{state | closed_uuids: closed}}

            state.active_owner == owner ->
              {:reply, {:ok, %{"ok" => true, "message" => "session stopped"}},
               %{state | active_owner: nil, closed_uuids: closed}}

            true ->
              {:reply,
               {:ok,
                %{
                  "ok" => false,
                  "error" => "another session owns this screen; cannot stop its session"
                }}, %{state | closed_uuids: closed}}
          end

        MapSet.member?(state.closed_uuids, owner) ->
          {:reply,
           {:ok, %{"ok" => false, "error" => "session already ended; start a new session"}},
           state}

        state.active_owner == nil or state.active_owner == owner ->
          {:reply, {:ok, %{"ok" => true, "message" => "ok"}}, %{state | active_owner: owner}}

        true ->
          {:reply,
           {:ok, %{"ok" => false, "error" => "another session already active on this device"}},
           state}
      end
    end

    defp fenced_uuid?(owner) do
      case String.split(owner, ":direct-screen:", parts: 2) do
        [_, suffix] ->
          case String.split(suffix, ":") do
            [ses, uuid] when ses != "" and byte_size(uuid) == 36 -> true
            _ -> false
          end

        _ ->
          false
      end
    end
  end

  defmodule CaptureEnvDispatch do
    @moduledoc false
    @behaviour SalixAgent.EnvDispatch

    @impl true
    def list_devices(_agent_id, _opts), do: {:ok, %{devices: [], next_cursor: nil}}

    @impl true
    def list_envs(_agent_id), do: {:ok, []}

    @impl true
    def get_device(_agent_id, _device_id), do: {:error, :not_found}

    @impl true
    def exec(_agent_id, _target, _cmd, _opts), do: {:error, :no_environment}

    @impl true
    def computer_use(agent_id, target, payload) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}, nil) do
        nil -> :ok
        pid -> SystemsRuntime.Proc.send(pid, {:direct_screen_end, agent_id, target, payload})
      end

      {:ok, %{"ok" => true, "output" => "session stopped"}}
    end

    @impl true
    def android(_agent_id, _target, _payload), do: {:error, :no_environment}

    @impl true
    def process_list(_agent_id, _target), do: {:error, :no_environment}

    @impl true
    def process_write(_agent_id, _target, _pid, _data, _opts), do: {:error, :no_environment}

    @impl true
    def process_tail(_agent_id, _target, _pid, _opts), do: {:error, :no_environment}

    @impl true
    def read_stream(_agent_id, _target, _opts), do: {:error, :no_environment}

    @impl true
    def write_stream(_agent_id, _target, _stream, _opts), do: {:error, :no_environment}
  end

  defmodule TwoRoundGateLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM
    require SystemsRuntime.Proc

    @impl true
    def complete(messages, tools), do: complete_stream(messages, tools, fn _ -> :ok end, [])

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(_messages, _tools, _on_delta, _opts) do
      owner = SystemsRuntime.PersistentTerm.get({__MODULE__, :owner})

      step =
        SystemsRuntime.Atomics.add_get(
          SystemsRuntime.PersistentTerm.get({__MODULE__, :counter}),
          1,
          1
        )

      if step == 1 do
        {:assistant, "checking computer use help",
         [
           %{
             id: "direct-screen-round-1",
             name: "call",
             args: %{"tool" => "env.computer_use", "params" => %{"action" => "help"}}
           }
         ]}
      else
        SystemsRuntime.Proc.send(owner, {:second_round_started, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :release_second_round ->
            {:assistant, "completed after second round",
             [
               %{
                 id: "direct-screen-end-turn",
                 name: "end_turn",
                 args: %{"outcome" => "done", "no_reply" => true}
               }
             ]}
        end
      end
    end
  end

  defmodule RetryableThenFinalLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    @impl true
    def complete(messages, tools), do: complete_stream(messages, tools, fn _ -> :ok end, [])

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(_messages, _tools, _on_delta, _opts) do
      if SystemsRuntime.Atomics.get(SystemsRuntime.PersistentTerm.get({__MODULE__, :mode}), 1) ==
           0 do
        SalixAgent.LLM.Error.http("anthropic", 503, ~s({"error":{"message":"overloaded"}}))
      else
        {:assistant, "recovered after retry",
         [
           %{
             id: "direct-screen-retry-done",
             name: "end_turn",
             args: %{"outcome" => "done", "no_reply" => true}
           }
         ]}
      end
    end
  end

  setup do
    DirectScreenComputerUse.create_table()
    :ok
  end

  test "unique per-lease session_scope isolates delayed end from a subsequent session or turn" do
    agent_id = "agt_lease_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_a = "ses1_lease_a"
    session_b = "ses1_lease_b"
    parent = SystemsRuntime.Proc.self()

    {:ok, scope_a, tok_a} =
      DirectScreenComputerUse.begin_call(agent_id, session_a, @target, :activating,
        actor_pid: nil
      )

    assert String.starts_with?(scope_a, "direct-screen:#{session_a}:")
    :ok = DirectScreenComputerUse.finish_call(tok_a, :acquired)
    assert DirectScreenComputerUse.active?(agent_id, session_a, @target)
    assert DirectScreenComputerUse.session_tracked?(agent_id, session_a)

    # Release session A with a gated async dispatch so its `end` stays in flight.
    gated_dispatch = fn aid, tgt, payload ->
      SystemsRuntime.Proc.send(
        parent,
        {:end_started, SystemsRuntime.Proc.self(), aid, tgt, payload}
      )

      SystemsRuntime.Proc.receive do
        :allow_end -> {:ok, %{"ok" => true}}
      end
    end

    :ok = DirectScreenComputerUse.release_session(agent_id, session_a, dispatch: gated_dispatch)
    settle_receive({:end_started, end_pid, ^agent_id, @target, %{"session_scope" => ^scope_a}})
    refute DirectScreenComputerUse.active?(agent_id, session_a, @target)
    refute DirectScreenComputerUse.session_tracked?(agent_id, session_a)

    # While A's end is still in flight, session B gets a distinct UUID scope and A's target
    # is exclusively closing (so A's new turn is refused with :session_closing until A's end finishes).
    {:ok, scope_b, tok_b} =
      DirectScreenComputerUse.begin_call(agent_id, session_b, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_b, :acquired)
    assert scope_b != scope_a

    assert {:error, :session_closing} =
             DirectScreenComputerUse.begin_call(agent_id, session_a, @target, :activating,
               actor_pid: nil
             )

    # Completing A's delayed end clears A's closing state without affecting B.
    SystemsRuntime.Proc.send(end_pid, :allow_end)

    assert settle_until(fn ->
             not DirectScreenComputerUse.closing?(agent_id, session_a, @target)
           end)

    assert DirectScreenComputerUse.active?(agent_id, session_b, @target)

    # Now A's second turn can acquire a fresh UUID scope distinct from both A1 and B.
    {:ok, scope_a2, tok_a2} =
      DirectScreenComputerUse.begin_call(agent_id, session_a, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_a2, :acquired)
    assert scope_a2 != scope_a
    assert scope_a2 != scope_b

    # Cleanup
    noop = fn _, _, _ -> {:ok, %{"ok" => true}} end

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_b, async: false, dispatch: noop)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_a, async: false, dispatch: noop)
  end

  test "brutal_kill of in-flight tool worker drains lease via caller monitor and dispatches end" do
    agent_id = "agt_kill_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_brutal_kill"
    parent = SystemsRuntime.Proc.self()

    dispatch = fn aid, tgt, payload ->
      SystemsRuntime.Proc.send(parent, {:dispatched, aid, tgt, payload})
      {:ok, %{"ok" => true}}
    end

    worker =
      SystemsRuntime.Proc.spawn(fn ->
        {:ok, scope, _tok} =
          DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
            actor_pid: nil
          )

        SystemsRuntime.Proc.send(parent, {:worker_acquired_token, scope})

        SystemsRuntime.Proc.receive do
          :never -> :ok
        end
      end)

    settle_receive({:worker_acquired_token, scope})
    assert DirectScreenComputerUse.active?(agent_id, session_id, @target)

    # Release while worker is still alive: defers end until worker finishes or dies.
    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: dispatch
      )

    refute_received {:dispatched, _, _, _}
    assert DirectScreenComputerUse.closing?(agent_id, session_id, @target)

    # Brutally kill the worker (bypassing try...catch): caller :DOWN drains in_flight and sends end.
    mon = SystemsRuntime.Proc.monitor(worker)
    SystemsRuntime.Proc.exit(worker, :kill)
    settle_receive({:DOWN, ^mon, :process, ^worker, :killed})

    settle_receive(
      {:dispatched, ^agent_id, @target,
       %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope}}
    )

    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)
  end

  test "explicit end enforces exclusive closing, ignores duplicate tokens, and defers while activating is in-flight" do
    agent_id = "agt_excl_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_excl_end"
    parent = SystemsRuntime.Proc.self()

    dispatch = fn aid, tgt, payload ->
      SystemsRuntime.Proc.send(parent, {:dispatched, aid, tgt, payload})
      {:ok, %{"ok" => true}}
    end

    # (a) Explicit end in-flight blocks concurrent activating with :session_closing.
    {:ok, scope_1, tok_1} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_1, :acquired)
    # Duplicate finish_call on already-consumed token is a no-op.
    :ok = DirectScreenComputerUse.finish_call(tok_1, :ended)
    assert DirectScreenComputerUse.active?(agent_id, session_id, @target)

    {:ok, ^scope_1, end_tok} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :end, actor_pid: nil)

    assert DirectScreenComputerUse.closing?(agent_id, session_id, @target)

    assert {:error, :session_closing} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
               actor_pid: nil
             )

    :ok = DirectScreenComputerUse.finish_call(end_tok, :ended)
    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)

    # (b) Explicit end while an activating call is in-flight defers to drain and auto-dispatches end.
    {:ok, scope_2, tok_2} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    assert {:ok, :deferred_to_drain} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :end,
               actor_pid: nil,
               async: false,
               dispatch: dispatch
             )

    refute_received {:dispatched, _, _, _}
    :ok = DirectScreenComputerUse.finish_call(tok_2, :acquired, async: false, dispatch: dispatch)

    assert_received {:dispatched, ^agent_id, @target,
                     %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope_2}}

    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)
  end

  test "transient end failure preserves original UUID scope, retries with backoff, and lets manual end reuse it" do
    agent_id = "agt_retry_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_end_retry"
    parent = SystemsRuntime.Proc.self()
    attempts = SystemsRuntime.Atomics.new(1, signed: false)

    flaky_dispatch = fn aid, tgt, payload ->
      n = SystemsRuntime.Atomics.add_get(attempts, 1, 1)
      SystemsRuntime.Proc.send(parent, {:end_attempt, n, aid, tgt, payload})

      if n == 1 do
        {:error, :offline}
      else
        {:ok, %{"ok" => true}}
      end
    end

    # (a) First end fails (:offline) -> stays closing -> retry fires with identical UUID scope and succeeds.
    {:ok, scope_1, tok_1} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_1, :acquired)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: flaky_dispatch,
        retry_backoff_ms: [50, 100]
      )

    assert_received {:end_attempt, 1, ^agent_id, @target, %{"session_scope" => ^scope_1}}
    assert DirectScreenComputerUse.closing?(agent_id, session_id, @target)

    assert {:error, :session_closing} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
               actor_pid: nil
             )

    settle_receive({:end_attempt, 2, ^agent_id, @target, %{"session_scope" => ^scope_1}})
    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)

    # (b) While waiting for retry backoff, manual explicit end reuses the exact same original UUID scope.
    {:ok, scope_2, tok_2} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_2, :acquired)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: fn _, _, _ -> {:ok, %{"ok" => false, "error" => "timeout"}} end,
        retry_backoff_ms: [5_000]
      )

    assert DirectScreenComputerUse.closing?(agent_id, session_id, @target)

    {:ok, ^scope_2, manual_end_tok} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :end, actor_pid: nil)

    :ok = DirectScreenComputerUse.finish_call(manual_end_tok, :ended)
    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)
  end

  test "concurrent batch calls preserve acquired lease when one fails and defer end until in-flight drains" do
    agent_id = "agt_conc_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_conc_batch"
    parent = SystemsRuntime.Proc.self()

    dispatch = fn aid, tgt, payload ->
      SystemsRuntime.Proc.send(parent, {:dispatched, aid, tgt, payload})
      {:ok, %{"ok" => true}}
    end

    # (a) X and Y overlap: Y succeeds, X fails later -> lease stays active and releases cleanly.
    {:ok, scope_1, tok_x} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    {:ok, ^scope_1, tok_y} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_y, :acquired)
    :ok = DirectScreenComputerUse.finish_call(tok_x, :not_started)
    assert DirectScreenComputerUse.active?(agent_id, session_id, @target)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: dispatch
      )

    assert_received {:dispatched, ^agent_id, @target,
                     %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope_1}}

    # (b) Release while an activating call is still in-flight defers `end` until finish_call.
    {:ok, scope_2, tok_in_flight} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: dispatch
      )

    refute_received {:dispatched, _, _, _}
    refute DirectScreenComputerUse.session_tracked?(agent_id, session_id)

    :ok =
      DirectScreenComputerUse.finish_call(tok_in_flight, :acquired,
        async: false,
        dispatch: dispatch
      )

    assert_received {:dispatched, ^agent_id, @target,
                     %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope_2}}
  end

  test "ordinary untracked chat sessions short-circuit in O(1) without dispatching" do
    agent_id = "agt_chat_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_plain_chat"
    parent = SystemsRuntime.Proc.self()

    refute DirectScreenComputerUse.session_tracked?(agent_id, session_id)
    refute DirectScreenComputerUse.active?(agent_id, session_id, @target)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: fn aid, tgt, payload ->
          SystemsRuntime.Proc.send(parent, {:unexpected_dispatch, aid, tgt, payload})
          {:ok, %{"ok" => true}}
        end
      )

    refute_received {:unexpected_dispatch, _, _, _}
  end

  test "dispatch raises are swallowed and park lease in pending_reconcile preserving original UUID scope" do
    agent_id = "agt_err_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_direct_err"

    {:ok, scope, tok} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok, :acquired)

    assert :ok ==
             DirectScreenComputerUse.release_session(agent_id, session_id,
               async: false,
               retry_backoff_ms: [],
               dispatch: fn _, _, _ -> raise "offline" end
             )

    refute DirectScreenComputerUse.active?(agent_id, session_id, @target)
    assert DirectScreenComputerUse.pending_reconcile?(agent_id, session_id, @target)

    # Next activating call receives {:reconcile_first, old_scope, token} with the exact original UUID scope.
    assert {:reconcile_first, ^scope, reconcile_tok} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
               actor_pid: nil
             )

    :ok = DirectScreenComputerUse.finish_call(reconcile_tok, :ended)
    refute DirectScreenComputerUse.pending_reconcile?(agent_id, session_id, @target)
    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)
  end

  test "killing backoff retry task recovers without stalling :session_closing" do
    agent_id = "agt_retry_kill_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_retry_kill"
    parent = SystemsRuntime.Proc.self()
    attempts = SystemsRuntime.Atomics.new(1, signed: false)

    flaky_dispatch = fn aid, tgt, payload ->
      n = SystemsRuntime.Atomics.add_get(attempts, 1, 1)
      SystemsRuntime.Proc.send(parent, {:retry_kill_attempt, n, aid, tgt, payload})
      if n == 1, do: {:error, :offline}, else: {:ok, %{"ok" => true}}
    end

    {:ok, scope, tok} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok, :acquired)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: flaky_dispatch,
        retry_backoff_ms: [60_000, 10]
      )

    assert_received {:retry_kill_attempt, 1, ^agent_id, @target, %{"session_scope" => ^scope}}
    assert DirectScreenComputerUse.closing?(agent_id, session_id, @target)

    # Kill the sleeping retry task directly; :DOWN must reschedule the next attempt (10ms) instead of stalling.
    %{leases: leases} = :sys.get_state(DirectScreenComputerUse)
    [%{retry_timer: %{pid: retry_pid}}] = Enum.filter(Map.values(leases), &(&1.scope == scope))
    SystemsRuntime.Proc.exit(retry_pid, :kill)

    settle_receive({:retry_kill_attempt, 2, ^agent_id, @target, %{"session_scope" => ^scope}})
    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)
  end

  test "GenServer restart recovers dead-actor lease into pending_reconcile and preserves live in-flight drain + acquired state" do
    agent_dead = "agt_restart_dead_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    agent_live = "agt_restart_live_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_dead = "ses1_ets_recover"
    session_live = "ses1_ets_inflight"
    parent = SystemsRuntime.Proc.self()

    # 1) Lease with nil actor_pid (simulates dead actor) -> should recover into :pending_reconcile.
    {:ok, scope_dead, tok_dead} =
      DirectScreenComputerUse.begin_call(agent_dead, session_dead, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_dead, :acquired)
    assert DirectScreenComputerUse.active?(agent_dead, session_dead, @target)

    # 2) Lease with live actor_pid and in-flight call (no finish_call, so persisted.acquired == false).
    {:ok, scope_live, tok_live} =
      DirectScreenComputerUse.begin_call(agent_live, session_live, @target, :activating,
        actor_pid: parent
      )

    # Single supervised restart of DirectScreenComputerUse.
    old_pid = SystemsRuntime.Proc.whereis(DirectScreenComputerUse)
    mon = SystemsRuntime.Proc.monitor(old_pid)
    SystemsRuntime.Proc.exit(old_pid, :kill)
    settle_receive({:DOWN, ^mon, :process, ^old_pid, :killed})

    assert settle_until(fn ->
             new_pid = SystemsRuntime.Proc.whereis(DirectScreenComputerUse)
             SystemsRuntime.Proc.is_process(new_pid) and new_pid != old_pid
           end)

    # Dead-actor lease is parked in :pending_reconcile with its exact original UUID scope intact.
    assert DirectScreenComputerUse.pending_reconcile?(agent_dead, session_dead, @target)

    assert {:ok, ^scope_dead, end_tok} =
             DirectScreenComputerUse.begin_call(agent_dead, session_dead, @target, :end,
               actor_pid: nil
             )

    :ok = DirectScreenComputerUse.finish_call(end_tok, :ended)
    refute DirectScreenComputerUse.pending_reconcile?(agent_dead, session_dead, @target)
    refute DirectScreenComputerUse.closing?(agent_dead, session_dead, @target)

    # Live-actor in-flight lease preserves drain protection (:deferred_to_drain) AND conservative acquired: true.
    assert DirectScreenComputerUse.active?(agent_live, session_live, @target)

    assert {:ok, :deferred_to_drain} =
             DirectScreenComputerUse.begin_call(agent_live, session_live, @target, :end,
               async: false,
               dispatch: fn aid, tgt, payload ->
                 SystemsRuntime.Proc.send(parent, {:recovered_inflight_end, aid, tgt, payload})
                 {:ok, %{"ok" => true}}
               end
             )

    refute_received {:recovered_inflight_end, _, _, _}

    # Even :not_started preserves conservative acquired: true from crash recovery and dispatches end on drain.
    :ok = DirectScreenComputerUse.finish_call(tok_live, :not_started)

    assert_received {:recovered_inflight_end, ^agent_live, @target,
                     %{"action" => "end", "session_scope" => ^scope_live}}

    refute DirectScreenComputerUse.active?(agent_live, session_live, @target)
    refute DirectScreenComputerUse.closing?(agent_live, session_live, @target)
  end

  test "R5 P1-1: concurrent end or release_session during reconcile cancels pending activation atomically" do
    {:ok, daemon} = FakeDirectScreenDaemon.start_link()
    agent_id = "agt_r5_p1_1_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_r5_p1_1"

    dispatch = fn aid, tgt, payload ->
      FakeDirectScreenDaemon.dispatch(daemon, aid, tgt, payload)
    end

    # Start session and park it in :pending_reconcile while offline.
    {:ok, scope1, tok1} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope1})

    :ok = DirectScreenComputerUse.finish_call(tok1, :acquired)

    :ok = FakeDirectScreenDaemon.set_offline(daemon, true)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        retry_backoff_ms: [],
        dispatch: dispatch
      )

    assert DirectScreenComputerUse.pending_reconcile?(agent_id, session_id, @target)

    # Device reconnects; new activating call receives {:reconcile_first, scope1, rec_tok}.
    :ok = FakeDirectScreenDaemon.set_offline(daemon, false)

    assert {:reconcile_first, ^scope1, rec_tok} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
               actor_pid: nil
             )

    # While reconcile end(scope1) is in flight, a concurrent explicit :end arrives!
    assert {:ok, :deferred_to_drain} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :end,
               actor_pid: nil
             )

    # Reconcile end(scope1) completes on daemon, then atomic finish_reconcile_and_begin returns {:cancelled}.
    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "end", "session_scope" => scope1})

    assert {:cancelled} = DirectScreenComputerUse.finish_reconcile_and_begin(rec_tok, :ended)
    refute DirectScreenComputerUse.active?(agent_id, session_id, @target)
    refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == nil

    # Repeat with release_session cancelling pending_activation while reconcile is in flight.
    {:ok, scope2, tok2} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope2})

    :ok = DirectScreenComputerUse.finish_call(tok2, :acquired)
    :ok = FakeDirectScreenDaemon.set_offline(daemon, true)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        retry_backoff_ms: [],
        dispatch: dispatch
      )

    :ok = FakeDirectScreenDaemon.set_offline(daemon, false)

    assert {:reconcile_first, ^scope2, rec_tok2} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
               actor_pid: nil
             )

    # session_tracked? must be true during pending_activation so release_session does not short-circuit.
    assert DirectScreenComputerUse.session_tracked?(agent_id, session_id)
    :ok = DirectScreenComputerUse.release_session(agent_id, session_id)

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "end", "session_scope" => scope2})

    assert {:cancelled} = DirectScreenComputerUse.finish_reconcile_and_begin(rec_tok2, :ended)
    refute DirectScreenComputerUse.active?(agent_id, session_id, @target)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == nil
  end

  test "R5/R6 P1-2: lease_id-bound pending_release replays on restart, handles late writes, and never kills future generations" do
    agent_id = "agt_r6_p1_2_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_r6_p1_2"
    parent = SystemsRuntime.Proc.self()

    # 1) Write lease_id-bound :pending_release into ETS, then restart GenServer and verify retirement.
    {:ok, scope1, {lease_id1, _ref1} = tok1} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: parent
      )

    :ok = DirectScreenComputerUse.finish_call(tok1, :acquired)
    assert DirectScreenComputerUse.active?(agent_id, session_id, @target)

    SystemsRuntime.ETS.insert(
      DirectScreenComputerUse,
      {{:pending_release, lease_id1}, parent}
    )

    old_pid = SystemsRuntime.Proc.whereis(DirectScreenComputerUse)
    mon = SystemsRuntime.Proc.monitor(old_pid)
    SystemsRuntime.Proc.exit(old_pid, :kill)
    settle_receive({:DOWN, ^mon, :process, ^old_pid, :killed})

    assert settle_until(fn ->
             new_pid = SystemsRuntime.Proc.whereis(DirectScreenComputerUse)
             SystemsRuntime.Proc.is_process(new_pid) and new_pid != old_pid
           end)

    refute DirectScreenComputerUse.active?(agent_id, session_id, @target)

    if DirectScreenComputerUse.closing?(agent_id, session_id, @target) do
      case DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :end) do
        {:ok, ^scope1, end_tok} -> :ok = DirectScreenComputerUse.finish_call(end_tok, :ended)
        _ -> :ok
      end
    end

    # 2) Late write AFTER new Server already finished init/1: inserting {{:pending_release, lease_id2}, parent}
    # + casting {:drain_pending_releases, [lease_id2]} retires lease 2 immediately via O(1) lookup.
    {:ok, scope2, {lease_id2, _ref2} = tok2} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: parent
      )

    :ok = DirectScreenComputerUse.finish_call(tok2, :acquired)
    assert DirectScreenComputerUse.active?(agent_id, session_id, @target)

    SystemsRuntime.ETS.insert(
      DirectScreenComputerUse,
      {{:pending_release, lease_id2}, parent}
    )

    SystemsRuntime.Server.cast(DirectScreenComputerUse, {:drain_pending_releases, [lease_id2]})

    assert settle_until(fn ->
             not DirectScreenComputerUse.active?(agent_id, session_id, @target)
           end)

    if DirectScreenComputerUse.closing?(agent_id, session_id, @target) do
      case DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :end) do
        {:ok, ^scope2, end_tok} -> :ok = DirectScreenComputerUse.finish_call(end_tok, :ended)
        _ -> :ok
      end
    end

    # 3) R7 P1: Pre-captured lease_id binding guarantees that a late explicit `end`, a late
    # `release_session`, or a late `:pending_release` captured for old lease_id2 NEVER touches
    # a newer lease_id3 of the same actor/session on a single-owner daemon!
    {:ok, daemon} = FakeDirectScreenDaemon.start_link()

    {:ok, scope3, {lease_id3, _ref3} = tok3} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: parent
      )

    assert lease_id3 != lease_id2

    assert {:ok, %{"ok" => true}} =
             FakeDirectScreenDaemon.dispatch(daemon, agent_id, @target, %{
               "action" => "start",
               "session_scope" => scope3
             })

    :ok = DirectScreenComputerUse.finish_call(tok3, :acquired)

    # Delayed explicit `end` and delayed `release_session` pre-captured for old lease_id2.
    assert {:ok, :already_closed} =
             SystemsRuntime.Server.call(
               DirectScreenComputerUse,
               {:begin_call, agent_id, session_id, @target, :end, MapSet.new([lease_id2]), []}
             )

    assert :ok =
             SystemsRuntime.Server.call(
               DirectScreenComputerUse,
               {:release_session, agent_id, session_id, MapSet.new([lease_id2]),
                [actor_pid: parent]}
             )

    # Delayed ETS :pending_release for old lease_id2 drained via targeted cast.
    SystemsRuntime.ETS.insert(
      DirectScreenComputerUse,
      {{:pending_release, lease_id2}, parent}
    )

    SystemsRuntime.Server.cast(DirectScreenComputerUse, {:drain_pending_releases, [lease_id2]})

    # Lease 3 MUST remain active and untouched on the single-owner daemon; stale key cleaned.
    assert DirectScreenComputerUse.active?(agent_id, session_id, @target)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == "#{agent_id}:#{scope3}"
    assert SystemsRuntime.ETS.lookup(DirectScreenComputerUse, {:pending_release, lease_id2}) == []

    # Cleanup lease 3 cleanly.
    assert {:ok, ^scope3, end_tok3} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :end)

    assert {:ok, %{"ok" => true}} =
             FakeDirectScreenDaemon.dispatch(daemon, agent_id, @target, %{
               "action" => "end",
               "session_scope" => scope3
             })

    :ok = DirectScreenComputerUse.finish_call(end_tok3, :ended)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == nil
  end

  test "R6/R7 P1-3 & P2-1: reconcile-to-new handoff keeps ETS {:tracked} continuous and hard capacity gate never silently evicts parked leases" do
    agent_id = "agt_r7_p1_3_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = "ses1_r7_p1_3"

    # P1-3: Park a lease in :pending_reconcile, begin reconcile, and verify ETS {:tracked} stays true
    # continuously through finish_reconcile_and_begin with zero leftover pending_activations_by_session.
    {:ok, old_scope, tok1} =
      DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok1, :acquired)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        retry_backoff_ms: [],
        dispatch: fn _, _, _ -> {:error, :offline} end
      )

    assert {:reconcile_first, ^old_scope, rec_tok} =
             DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating,
               actor_pid: nil
             )

    assert DirectScreenComputerUse.session_tracked?(agent_id, session_id)

    assert {:ok, new_scope, tok2} =
             DirectScreenComputerUse.finish_reconcile_and_begin(rec_tok, :ended)

    assert new_scope != old_scope
    assert DirectScreenComputerUse.session_tracked?(agent_id, session_id)
    assert :sys.get_state(DirectScreenComputerUse).pending_activations_by_session == %{}

    :ok = DirectScreenComputerUse.finish_call(tok2, :acquired)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_id,
        async: false,
        dispatch: fn _, _, _ -> {:ok, %{"ok" => true}} end
      )

    # P2-1: Hard pre-mint capacity gate never silently evicts any parked lease (confirmed or unknown).
    owner_agent = "agt_r7_p2_1_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    owner_session = "ses1_confirmed_owner"

    {:ok, _confirmed_scope, confirmed_tok} =
      DirectScreenComputerUse.begin_call(owner_agent, owner_session, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(confirmed_tok, :acquired)

    unconfirmed_sessions =
      for i <- 1..7 do
        s = "ses1_unconfirmed_#{i}"

        {:ok, _sc, t} =
          DirectScreenComputerUse.begin_call(owner_agent, s, @target, :activating, actor_pid: nil)

        :ok = DirectScreenComputerUse.finish_call(t, :unknown)
        s
      end

    offline_opts = [
      async: false,
      retry_backoff_ms: [],
      dispatch: fn _, _, _ -> {:error, :offline} end
    ]

    all_sessions = [owner_session | unconfirmed_sessions]

    for s <- all_sessions do
      :ok = DirectScreenComputerUse.release_session(owner_agent, s, offline_opts)
    end

    # All 8 parked entries (1 confirmed + 7 unknown) MUST remain intact — zero silent eviction.
    for s <- all_sessions do
      assert DirectScreenComputerUse.pending_reconcile?(owner_agent, s, @target)
    end

    # While all 8 parked entries are busy being reconciled (explicit_end attached), a 9th session
    # hits the hard pre-mint gate {:error, :reconcile_capacity_full}.
    reconcile_tokens =
      for s <- all_sessions do
        {:ok, _sc, et} = DirectScreenComputerUse.begin_call(owner_agent, s, @target, :end)
        et
      end

    assert {:error, :reconcile_capacity_full} =
             DirectScreenComputerUse.begin_call(owner_agent, "ses1_ninth", @target, :activating,
               actor_pid: nil
             )

    # Cleanup all 8 parked leases cleanly.
    for et <- reconcile_tokens do
      :ok = DirectScreenComputerUse.finish_call(et, :ended)
    end

    for s <- all_sessions do
      refute DirectScreenComputerUse.pending_reconcile?(owner_agent, s, @target)
    end
  end

  test "R8 P1-1: pre-minted next_lease_id makes reconcile-to-active handoff exact and isolates cross-session compensation" do
    {:ok, daemon} = FakeDirectScreenDaemon.start_link()
    agent_id = "agt_r8_p1_1_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_a = "ses1_r8_a"
    session_b = "ses1_r8_b"
    session_c = "ses1_r8_c"

    dispatch = fn aid, tgt, payload ->
      FakeDirectScreenDaemon.dispatch(daemon, aid, tgt, payload)
    end

    # Park session A's U1 while offline.
    {:ok, scope_a, {lease_id_a, _} = tok_a} =
      DirectScreenComputerUse.begin_call(agent_id, session_a, @target, :activating,
        actor_pid: nil
      )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope_a})

    :ok = DirectScreenComputerUse.finish_call(tok_a, :acquired)
    :ok = FakeDirectScreenDaemon.set_offline(daemon, true)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_a,
        async: false,
        retry_backoff_ms: [],
        dispatch: dispatch
      )

    :ok = FakeDirectScreenDaemon.set_offline(daemon, false)

    # 1) Session B begins reconciling U1 -> ETS {:tracked} records B's pre-minted U2 (NOT U1!).
    assert {:reconcile_first, ^scope_a, rec_tok_b} =
             DirectScreenComputerUse.begin_call(agent_id, session_b, @target, :activating,
               actor_pid: nil
             )

    [{{:tracked, ^agent_id, ^session_b}, %{pending_activations: pa_map}}] =
      SystemsRuntime.ETS.lookup(DirectScreenComputerUse, {:tracked, agent_id, session_b})

    [pre_minted_u2] = Map.keys(pa_map)
    assert pre_minted_u2 != lease_id_a

    # Simulate B failing reconcile (device blip) so U1 parks back, while B's stale compensation holds U2.
    assert {:error, :reconcile_failed} =
             DirectScreenComputerUse.finish_reconcile_and_begin(rec_tok_b, :unknown)

    # Now session C starts reconciling the SAME U1 with its own independent pre-minted U3.
    assert {:reconcile_first, ^scope_a, rec_tok_c} =
             DirectScreenComputerUse.begin_call(agent_id, session_c, @target, :activating,
               actor_pid: nil
             )

    [{{:tracked, ^agent_id, ^session_c}, %{pending_activations: pa_map_c}}] =
      SystemsRuntime.ETS.lookup(DirectScreenComputerUse, {:tracked, agent_id, session_c})

    [pre_minted_u3] = Map.keys(pa_map_c)
    assert pre_minted_u3 != lease_id_a
    assert pre_minted_u3 != pre_minted_u2

    # B's late :pending_release carrying B's U2 MUST NOT cancel C's reconcile of U1!
    SystemsRuntime.ETS.insert(DirectScreenComputerUse, {{:pending_release, pre_minted_u2}, nil})

    SystemsRuntime.Server.cast(
      DirectScreenComputerUse,
      {:drain_pending_releases, [pre_minted_u2]}
    )

    # C finishes closing U1 on daemon and atomically mints its exact pre-minted U3!
    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "end", "session_scope" => scope_a})

    assert {:ok, scope_c, {^pre_minted_u3, _} = tok_c} =
             DirectScreenComputerUse.finish_reconcile_and_begin(rec_tok_c, :ended)

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope_c})

    :ok = DirectScreenComputerUse.finish_call(tok_c, :acquired)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == "#{agent_id}:#{scope_c}"

    # 2) Handoff race: a release_session or explicit `end` that captured pre_minted_u3 BEFORE
    # finish_reconcile_and_begin and executes AFTER it still targets the exact active U3 and closes it!
    assert {:ok, ^scope_c, end_tok_c} =
             SystemsRuntime.Server.call(
               DirectScreenComputerUse,
               {:begin_call, agent_id, session_c, @target, :end, MapSet.new([pre_minted_u3]), []}
             )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "end", "session_scope" => scope_c})

    :ok = DirectScreenComputerUse.finish_call(end_tok_c, :ended)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == nil
    refute DirectScreenComputerUse.active?(agent_id, session_c, @target)
  end

  test "R8 P1-2 & P2-1: cross-agent capacity isolation (260 offline devices on X never block Y) and full-lifecycle per-device cap of 8" do
    agent_x = "agt_r8_x_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    agent_y = "agt_r8_y_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    offline_opts = [
      async: false,
      retry_backoff_ms: [],
      dispatch: fn _, _, _ -> {:error, :offline} end
    ]

    # Park 260 distinct offline devices under agent_x (exceeding old 256 global cap).
    x_targets =
      for i <- 1..260 do
        tgt = %{device_id: "dev_x_#{i}", environment_id: "env_x_#{i}"}
        ses = "ses1_x_#{i}"

        {:ok, _sc, tok} =
          DirectScreenComputerUse.begin_call(agent_x, ses, tgt, :activating, actor_pid: nil)

        :ok = DirectScreenComputerUse.finish_call(tok, :acquired)
        :ok = DirectScreenComputerUse.release_session(agent_x, ses, offline_opts)
        {ses, tgt}
      end

    # Agent Y's online device is 100% unaffected by Agent X's 260 parked devices.
    {:ok, scope_y, tok_y} =
      DirectScreenComputerUse.begin_call(agent_y, "ses1_y", @target, :activating, actor_pid: nil)

    :ok = DirectScreenComputerUse.finish_call(tok_y, :acquired)
    assert DirectScreenComputerUse.active?(agent_y, "ses1_y", @target)

    # Full-lifecycle per-device cap: 7 more active sessions on {agent_y, @target} (total 8 active)
    # succeed, and the 9th is immediately rejected with {:error, :reconcile_capacity_full}.
    extra_y =
      for i <- 2..8 do
        ses = "ses1_y_#{i}"

        {:ok, _sc, tok} =
          DirectScreenComputerUse.begin_call(agent_y, ses, @target, :activating, actor_pid: nil)

        :ok = DirectScreenComputerUse.finish_call(tok, :acquired)
        ses
      end

    assert {:error, :reconcile_capacity_full} =
             DirectScreenComputerUse.begin_call(agent_y, "ses1_y_9", @target, :activating,
               actor_pid: nil
             )

    # Cleanup all Y active leases and X parked leases cleanly.
    ok_opts = [async: false, dispatch: fn _, _, _ -> {:ok, %{"ok" => true}} end]
    :ok = DirectScreenComputerUse.release_session(agent_y, "ses1_y", ok_opts)

    for ses <- extra_y do
      :ok = DirectScreenComputerUse.release_session(agent_y, ses, ok_opts)
    end

    assert is_binary(scope_y)

    for {ses, tgt} <- x_targets do
      {:ok, _sc, et} = DirectScreenComputerUse.begin_call(agent_x, ses, tgt, :end)
      :ok = DirectScreenComputerUse.finish_call(et, :ended)
    end
  end

  test "R9 P1 & P2: same-key concurrent reconcile is mutually exclusive and idle begin+end closes first activation" do
    {:ok, daemon} = FakeDirectScreenDaemon.start_link()
    agent_id = "agt_r9_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_a = "ses1_r9_a"
    session_b = "ses1_r9_b"
    session_idle = "ses1_r9_idle"

    dispatch = fn aid, tgt, payload ->
      FakeDirectScreenDaemon.dispatch(daemon, aid, tgt, payload)
    end

    # 1) Park session A's U1 while offline.
    {:ok, scope_a, tok_a} =
      DirectScreenComputerUse.begin_call(agent_id, session_a, @target, :activating,
        actor_pid: nil
      )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope_a})

    :ok = DirectScreenComputerUse.finish_call(tok_a, :acquired)
    :ok = FakeDirectScreenDaemon.set_offline(daemon, true)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_a,
        async: false,
        retry_backoff_ms: [],
        dispatch: dispatch
      )

    :ok = FakeDirectScreenDaemon.set_offline(daemon, false)

    # B1 begins reconciling U1 (reserving U2 on {agent_id, session_b, @target}).
    assert {:reconcile_first, ^scope_a, rec_tok_b1} =
             DirectScreenComputerUse.begin_call(agent_id, session_b, @target, :activating,
               actor_pid: nil
             )

    # Concurrent B2 on the SAME key MUST be rejected with {:error, :session_closing} (never minting U3!).
    assert {:error, :session_closing} =
             DirectScreenComputerUse.begin_call(agent_id, session_b, @target, :activating,
               actor_pid: nil
             )

    # Public release_session captures U2 and cancels B1's pending activation.
    :ok = DirectScreenComputerUse.release_session(agent_id, session_b)

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "end", "session_scope" => scope_a})

    assert {:cancelled} = DirectScreenComputerUse.finish_reconcile_and_begin(rec_tok_b1, :ended)
    refute DirectScreenComputerUse.active?(agent_id, session_b, @target)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == nil
    assert :sys.get_state(DirectScreenComputerUse).pending_activation_by_key == %{}

    # 2) Idle target: begin_call(:activating) enqueued first, followed by an `end` whose pre-call
    # ETS snapshot was empty -> `end` closes the newly minted lease via :deferred_to_drain!
    {:ok, scope_idle, tok_idle} =
      DirectScreenComputerUse.begin_call(agent_id, session_idle, @target, :activating,
        actor_pid: nil
      )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope_idle})

    assert {:ok, :deferred_to_drain} =
             SystemsRuntime.Server.call(
               DirectScreenComputerUse,
               {:begin_call, agent_id, session_idle, @target, :end, MapSet.new(),
                [async: false, dispatch: dispatch]}
             )

    :ok = DirectScreenComputerUse.finish_call(tok_idle, :acquired)
    refute DirectScreenComputerUse.active?(agent_id, session_idle, @target)
    refute DirectScreenComputerUse.closing?(agent_id, session_idle, @target)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == nil
  end

  test "R10 P1 & P2-1: queued begin rejects dead actor/caller without consuming capacity, and active owner reuses lease despite parked sibling" do
    agent_id = "agt_r10_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_dead_actor = "ses1_r10_dead_actor"
    session_b = "ses1_r10_b"
    session_c = "ses1_r10_c"
    parent = SystemsRuntime.Proc.self()

    # 1) Actor exits while begin_call(:activating) is queued in tracker mailbox.
    # Register a stand-in actor in SalixAgent.Registry so public begin_call binds its PID before call.
    actor_pid =
      SystemsRuntime.Proc.spawn(fn ->
        {:ok, _} =
          SystemsRuntime.Registry.register(
            SalixAgent.Registry,
            SalixAgent.InternalSessionActor.key(agent_id, session_dead_actor),
            :actor
          )

        SystemsRuntime.Proc.send(parent, {:r10_actor_ready, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :stop -> :ok
        end
      end)

    settle_receive({:r10_actor_ready, ^actor_pid})

    :ok = :sys.suspend(DirectScreenComputerUse)

    worker =
      SystemsRuntime.Proc.spawn(fn ->
        SystemsRuntime.Proc.send(parent, :r10_worker_calling)

        res =
          DirectScreenComputerUse.begin_call(agent_id, session_dead_actor, @target, :activating)

        SystemsRuntime.Proc.send(parent, {:r10_worker_result, res})
      end)

    settle_receive(:r10_worker_calling)

    # Give worker a turn to look up actor_pid from Registry and enqueue Server.call before actor exits.
    assert settle_until(fn ->
             {:message_queue_len, len} =
               Process.info(
                 SystemsRuntime.Proc.whereis(DirectScreenComputerUse),
                 :message_queue_len
               )

             len >= 1
           end)

    # Actor exits while begin_call is queued!
    actor_mon = SystemsRuntime.Proc.monitor(actor_pid)
    SystemsRuntime.Proc.exit(actor_pid, :kill)
    settle_receive({:DOWN, ^actor_mon, :process, ^actor_pid, :killed})

    # 2) Also enqueue 10 workers that die BEFORE tracker resumes (must consume 0 device_leases slots!).
    dead_workers =
      for i <- 1..10 do
        w =
          SystemsRuntime.Proc.spawn(fn ->
            DirectScreenComputerUse.begin_call(
              agent_id,
              "ses1_r10_dead_w_#{i}",
              @target,
              :activating,
              actor_pid: nil
            )
          end)

        {w, SystemsRuntime.Proc.monitor(w)}
      end

    assert settle_until(fn ->
             {:message_queue_len, len} =
               Process.info(
                 SystemsRuntime.Proc.whereis(DirectScreenComputerUse),
                 :message_queue_len
               )

             len >= 11
           end)

    for {w, mon} <- dead_workers do
      SystemsRuntime.Proc.exit(w, :kill)
      settle_receive({:DOWN, ^mon, :process, ^w, :killed})
    end

    :ok = :sys.resume(DirectScreenComputerUse)

    settle_receive({:r10_worker_result, {:cancelled}})
    _ = worker
    refute DirectScreenComputerUse.active?(agent_id, session_dead_actor, @target)

    assert Map.get(:sys.get_state(DirectScreenComputerUse).device_leases, {agent_id, @target}) ==
             nil

    # 3) P2-1: Active owner B reuses its lease directly even when sibling session C is parked on the same device.
    {:ok, scope_b, tok_b1} =
      DirectScreenComputerUse.begin_call(agent_id, session_b, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_b1, :acquired)

    {:ok, _scope_c, tok_c} =
      DirectScreenComputerUse.begin_call(agent_id, session_c, @target, :activating,
        actor_pid: nil
      )

    :ok = DirectScreenComputerUse.finish_call(tok_c, :acquired)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_c,
        async: false,
        retry_backoff_ms: [],
        dispatch: fn _, _, _ -> {:error, :offline} end
      )

    assert DirectScreenComputerUse.pending_reconcile?(agent_id, session_c, @target)

    # B calls begin_call(:activating) again -> must reuse scope_b directly, never :session_closing!
    assert {:ok, ^scope_b, tok_b2} =
             DirectScreenComputerUse.begin_call(agent_id, session_b, @target, :activating,
               actor_pid: nil
             )

    :ok = DirectScreenComputerUse.finish_call(tok_b2, :acquired)

    # Cleanup B and C cleanly.
    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_b,
        async: false,
        dispatch: fn _, _, _ -> {:ok, %{"ok" => true}} end
      )

    {:ok, _sc, et_c} = DirectScreenComputerUse.begin_call(agent_id, session_c, @target, :end)
    :ok = DirectScreenComputerUse.finish_call(et_c, :ended)
  end

  test "R5 P1-3: real 4-step backoff exhaustion parks in pending_reconcile and cross-session B reconciles A without touching active C" do
    {:ok, daemon} = FakeDirectScreenDaemon.start_link()
    agent_id = "agt_r5_p1_3_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_a = "ses1_r5_a"
    session_b = "ses1_r5_b"
    session_c = "ses1_r5_c"

    dispatch = fn aid, tgt, payload ->
      FakeDirectScreenDaemon.dispatch(daemon, aid, tgt, payload)
    end

    attempts = SystemsRuntime.Atomics.new(1, signed: false)

    counting_dispatch = fn aid, tgt, payload ->
      SystemsRuntime.Atomics.add_get(attempts, 1, 1)
      dispatch.(aid, tgt, payload)
    end

    # Session A starts on daemon.
    {:ok, scope_a, tok_a} =
      DirectScreenComputerUse.begin_call(agent_id, session_a, @target, :activating,
        actor_pid: nil
      )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope_a})

    :ok = DirectScreenComputerUse.finish_call(tok_a, :acquired)

    # Device goes offline; release_session uses REAL default 4-step backoff (initial + 4 retries = 5 attempts).
    :ok = FakeDirectScreenDaemon.set_offline(daemon, true)

    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_a, dispatch: counting_dispatch)

    assert settle_until(fn ->
             DirectScreenComputerUse.pending_reconcile?(agent_id, session_a, @target)
           end)

    assert SystemsRuntime.Atomics.get(attempts, 1) == 5

    # Device reconnects; daemon still holds session A as sole owner.
    :ok = FakeDirectScreenDaemon.set_offline(daemon, false)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == "#{agent_id}:#{scope_a}"

    # Session B on the same {agent_id, @target} automatically gets {:reconcile_first, scope_a, rec_tok}.
    assert {:reconcile_first, ^scope_a, rec_tok} =
             DirectScreenComputerUse.begin_call(agent_id, session_b, @target, :activating,
               actor_pid: nil
             )

    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "end", "session_scope" => scope_a})

    assert {:ok, scope_b, tok_b} =
             DirectScreenComputerUse.finish_reconcile_and_begin(rec_tok, :ended)

    assert scope_b != scope_a
    assert String.starts_with?(scope_b, "direct-screen:#{session_b}:")
    refute DirectScreenComputerUse.pending_reconcile?(agent_id, session_a, @target)

    # Session B starts cleanly on the single-owner daemon now that A was closed.
    assert {:ok, %{"ok" => true}} =
             dispatch.(agent_id, @target, %{"action" => "start", "session_scope" => scope_b})

    :ok = DirectScreenComputerUse.finish_call(tok_b, :acquired)
    assert FakeDirectScreenDaemon.state(daemon).active_owner == "#{agent_id}:#{scope_b}"

    # An active session B is NEVER reconciled/stopped by another session C on the same device.
    assert {:ok, scope_c, tok_c} =
             DirectScreenComputerUse.begin_call(agent_id, session_c, @target, :activating,
               actor_pid: nil
             )

    assert scope_c != scope_b
    assert DirectScreenComputerUse.active?(agent_id, session_b, @target)
    :ok = DirectScreenComputerUse.finish_call(tok_c, :not_started)

    # Cleanup B cleanly.
    :ok =
      DirectScreenComputerUse.release_session(agent_id, session_b,
        async: false,
        dispatch: dispatch
      )

    assert FakeDirectScreenDaemon.state(daemon).active_owner == nil
  end

  describe "InternalSessionActor lifecycle integration" do
    setup do
      SalixAgent.TestSupport.stop_all_agents()

      prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
      prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
      prev_dispatch = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
      prev_retry_base = SystemsRuntime.get_env(:salix_agent, :llm_activation_retry_base_ms)

      SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)

      if SystemsRuntime.Proc.whereis(S3.Fake) do
        S3.Fake.reset()
      else
        start_supervised!(S3.Fake)
      end

      start_supervised!(Mock)
      SystemsRuntime.put_env(:salix_agent, :llm, Mock)
      SystemsRuntime.put_env(:salix_agent, :env_dispatch, CaptureEnvDispatch)
      SystemsRuntime.PersistentTerm.put({CaptureEnvDispatch, :owner}, SystemsRuntime.Proc.self())

      on_exit(fn ->
        SalixAgent.TestSupport.stop_all_agents()
        SystemsRuntime.PersistentTerm.erase({CaptureEnvDispatch, :owner})
        put_or_delete_env(:salix_store, :s3_backend, prev_store)
        put_or_delete_env(:salix_agent, :llm, prev_llm)
        put_or_delete_env(:salix_agent, :env_dispatch, prev_dispatch)
        put_or_delete_env(:salix_agent, :llm_activation_retry_base_ms, prev_retry_base)
      end)

      agent_id = SalixAgent.TestSupport.new_agent_id()
      SalixAgent.TestSupport.create_control_agent!(agent_id)
      {:ok, agent_id: agent_id}
    end

    test "Fleet.terminate_child (skipping terminate/2) still releases via monitor without touching a restarted actor",
         %{agent_id: agent_id} do
      session_id = "ses1_0000000000000000971"
      {:ok, pid1} = InternalSessionFleet.ensure_started(agent_id, session_id)

      {:ok, scope1, tok1} =
        DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(tok1, :acquired)

      ref = SystemsRuntime.Proc.monitor(pid1)
      :ok = Fleet.terminate_child(pid1)
      settle_receive({:DOWN, ^ref, :process, ^pid1, _reason})

      settle_receive(
        {:direct_screen_end, ^agent_id, @target,
         %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope1}}
      )

      refute DirectScreenComputerUse.active?(agent_id, session_id, @target)

      # Restart actor and open a new lease; stale release from pid1 cannot release pid2's lease.
      {:ok, pid2} = InternalSessionFleet.ensure_started(agent_id, session_id)

      {:ok, scope2, tok2} =
        DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(tok2, :acquired)
      assert scope2 != scope1

      :ok = DirectScreenComputerUse.release_session(agent_id, session_id, actor_pid: pid1)
      assert DirectScreenComputerUse.active?(agent_id, session_id, @target)
      refute_received {:direct_screen_end, _, _, _}

      # Cleanly release pid2's lease before test exit so no async retry timer outlives the test.
      :ok = DirectScreenComputerUse.release_session(agent_id, session_id, actor_pid: pid2)

      settle_receive(
        {:direct_screen_end, ^agent_id, @target,
         %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope2}}
      )

      refute DirectScreenComputerUse.closing?(agent_id, session_id, @target)
    end

    test "a direct Worker reuses a lease, prefetches the next round and expires only after 90 idle seconds",
         %{agent_id: agent} do
      session = SalixStore.Ids.new_session_id()
      {:ok, _} = Fleet.ensure_started(agent, create: true)
      {:ok, actor} = InternalSessionFleet.ensure_started(agent, session)
      settle()
      Mock.script([{:final, "ready"}, {:final, "done"}])

      trace = :trace.session_create(:quick_cua_rounds, SystemsRuntime.Proc.self(), [])

      try do
        for {mod, _, _} = mfa <- [
              {SalixAgent.MiniskillSelector, :start, 5},
              {SalixAgent.MiniskillSelector, :finish, 2},
              {SalixAgent.RoundConfig, :prefetch_round_refresh, 3},
              {SalixAgent.RoundConfig, :join_round_refresh, 3}
            ] do
          assert SystemsRuntime.Proc.ensure_loaded?(mod)
          assert :trace.function(trace, mfa, true, [:local]) == 1
        end

        :trace.process(trace, actor, true, [:call, :arity])

        {:ok, scope, token} =
          DirectScreenComputerUse.begin_call(agent, session, @target, :activating)

        :ok = DirectScreenComputerUse.finish_call(token, :acquired)
        direct_turn(agent, session, 1)
        assert DirectScreenComputerUse.active?(agent, session, @target)
        {stale, _} = :sys.get_state(actor).screen_idle_timer
        settle_after(45_000)
        direct_turn(agent, session, 2)
        SystemsRuntime.Proc.send(actor, {:screen_idle, stale})
        settle_after(89_999)
        assert DirectScreenComputerUse.active?(agent, session, @target)
        refute_received {:direct_screen_end, _, _, _}
        settle_after(1)
        assert_received {:direct_screen_end, ^agent, @target, %{"session_scope" => ^scope}}
        refute DirectScreenComputerUse.active?(agent, session, @target)

        ref = :trace.delivered(trace, actor)
        settle_receive({:trace_delivered, ^actor, ^ref})

        assert_received {:trace, ^actor, :call,
                         {SalixAgent.RoundConfig, :prefetch_round_refresh, 3}}

        assert_received {:trace, ^actor, :call, {SalixAgent.RoundConfig, :join_round_refresh, 3}}
        refute_received {:trace, ^actor, :call, {SalixAgent.MiniskillSelector, _, _}}
      after
        :trace.session_destroy(trace)
      end
    end

    test "a closing delivery releases the screen without a separate close notification",
         %{agent_id: agent} do
      session = SalixStore.Ids.new_session_id()
      {:ok, _} = Fleet.ensure_started(agent, create: true)
      {:ok, actor} = InternalSessionFleet.ensure_started(agent, session)
      settle()
      Mock.script([{:final, "ready"}, {:final, "cancelled"}])

      {:ok, scope, token} =
        DirectScreenComputerUse.begin_call(agent, session, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(token, :acquired)
      direct_turn(agent, session, 1)
      assert DirectScreenComputerUse.active?(agent, session, @target)

      trace = :trace.session_create(:quick_cua_close, SystemsRuntime.Proc.self(), [])

      try do
        materialize = {SalixAgent.RoundConfig, :materialize_round_snapshot, 3}
        prefetch = {SalixAgent.RoundConfig, :prefetch_round_refresh, 3}
        :trace.function(trace, materialize, [{:_, [], [{:return_trace}]}], [:local])
        :trace.function(trace, prefetch, true, [:local])
        :trace.process(trace, actor, true, [:call, :arity])

        direct_turn(agent, session, 2, %{"quick_cua_closed" => true})
        assert_received {:direct_screen_end, ^agent, @target, %{"session_scope" => ^scope}}
        refute DirectScreenComputerUse.active?(agent, session, @target)
        assert %{quick_cua: :closed, screen_idle_timer: nil} = :sys.get_state(actor)

        ref = :trace.delivered(trace, actor)
        settle_receive({:trace_delivered, ^actor, ^ref})

        assert_received {:trace, ^actor, :return_from, ^materialize,
                         {:ok, %{session_config: %{tool_disclosure: %{"quick_cua" => true}}}}}

        refute_received {:trace, ^actor, :call, ^prefetch}
      after
        :trace.session_destroy(trace)
      end
    end

    test "a Task close notification marks the session closed and releases the screen",
         %{agent_id: agent} do
      session = SalixStore.Ids.new_session_id()
      {:ok, _} = Fleet.ensure_started(agent, create: true)
      {:ok, actor} = InternalSessionFleet.ensure_started(agent, session)
      settle()
      Mock.script([{:final, "ready"}])

      {:ok, scope, token} =
        DirectScreenComputerUse.begin_call(agent, session, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(token, :acquired)
      direct_turn(agent, session, 1)
      assert DirectScreenComputerUse.active?(agent, session, @target)
      assert %{quick_cua: true, screen_idle_timer: {_, _}} = :sys.get_state(actor)

      SalixAgent.InternalSessionActor.release_quick_cua(agent, session)
      assert %{quick_cua: :closed, screen_idle_timer: nil} = :sys.get_state(actor)
      settle()

      assert_received {:direct_screen_end, ^agent, @target,
                       %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope}}

      refute DirectScreenComputerUse.active?(agent, session, @target)
      refute DirectScreenComputerUse.closing?(agent, session, @target)
    end

    test "settling an InternalSessionActor round releases active direct-screen session", %{
      agent_id: agent_id
    } do
      session_id = "ses1_0000000000000000972"

      {:ok, _pid} = InternalSessionFleet.ensure_started(agent_id, session_id)
      settle()

      {:ok, scope, tok} =
        DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(tok, :acquired)
      Mock.script([{:final, "done on physical screen"}])

      assert {:ok, :created} =
               SalixAgent.deliver(
                 agent_id,
                 %{
                   content: "finish task",
                   session_id: session_id,
                   role: "user",
                   created_at: SystemsClock.system_time(:second)
                 },
                 source_message_id: "direct-screen:settle:1"
               )

      settle_receive(
        {:direct_screen_end, ^agent_id, @target,
         %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope}}
      )

      refute DirectScreenComputerUse.active?(agent_id, session_id, @target)
    end

    test "round_boundary between tool rounds keeps direct-screen active until final settlement",
         %{agent_id: agent_id} do
      session_id = "ses1_0000000000000000973"
      counter = SystemsRuntime.Atomics.new(1, signed: false)
      SystemsRuntime.PersistentTerm.put({TwoRoundGateLLM, :owner}, SystemsRuntime.Proc.self())
      SystemsRuntime.PersistentTerm.put({TwoRoundGateLLM, :counter}, counter)
      SystemsRuntime.put_env(:salix_agent, :llm, TwoRoundGateLLM)

      on_exit(fn ->
        SystemsRuntime.PersistentTerm.erase({TwoRoundGateLLM, :owner})
        SystemsRuntime.PersistentTerm.erase({TwoRoundGateLLM, :counter})
      end)

      {:ok, _pid} = InternalSessionFleet.ensure_started(agent_id, session_id)
      settle()

      {:ok, scope, tok} =
        DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(tok, :acquired)

      assert {:ok, :created} =
               SalixAgent.deliver(
                 agent_id,
                 %{
                   content: "inspect then finish",
                   session_id: session_id,
                   role: "user",
                   created_at: SystemsClock.system_time(:second)
                 },
                 source_message_id: "direct-screen:round-boundary:1"
               )

      settle_receive({:second_round_started, llm_pid})

      # Round 1 settled with :round_boundary; direct-screen must still be active.
      assert DirectScreenComputerUse.active?(agent_id, session_id, @target)
      refute_received {:direct_screen_end, _, _, _}

      SystemsRuntime.Proc.send(llm_pid, :release_second_round)

      settle_receive(
        {:direct_screen_end, ^agent_id, @target,
         %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope}}
      )

      refute DirectScreenComputerUse.active?(agent_id, session_id, @target)
    end

    test "retryable LLM failure keeps direct-screen alive across llm_retry_timer until retry succeeds",
         %{agent_id: agent_id} do
      session_id = "ses1_0000000000000000974"
      mode = SystemsRuntime.Atomics.new(1, signed: false)
      SystemsRuntime.PersistentTerm.put({RetryableThenFinalLLM, :mode}, mode)
      SystemsRuntime.put_env(:salix_agent, :llm, RetryableThenFinalLLM)
      SystemsRuntime.put_env(:salix_agent, :llm_activation_retry_base_ms, 2_000)

      on_exit(fn ->
        SystemsRuntime.PersistentTerm.erase({RetryableThenFinalLLM, :mode})
      end)

      {:ok, _pid} = InternalSessionFleet.ensure_started(agent_id, session_id)
      settle()

      {:ok, scope, tok} =
        DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(tok, :acquired)

      assert {:ok, :created} =
               SalixAgent.deliver(
                 agent_id,
                 %{
                   content: "retryable physical screen turn",
                   session_id: session_id,
                   role: "user",
                   created_at: SystemsClock.system_time(:second)
                 },
                 source_message_id: "direct-screen:retryable:1"
               )

      # Wait until the retryable failure is durably recorded with llm_retry_at_ms.
      assert settle_until(fn ->
               case InternalSessionStore.with_session(
                      agent_id,
                      session_id,
                      &InternalSession.llm_retry_at_ms/1
                    ) do
                 ms when is_integer(ms) -> true
                 _ -> false
               end
             end)

      # Actor is waiting on llm_retry_timer -> direct-screen must NOT be released yet.
      assert DirectScreenComputerUse.active?(agent_id, session_id, @target)
      refute_received {:direct_screen_end, _, _, _}

      # Allow retry to succeed and advance clock via settle_receive.
      SystemsRuntime.Atomics.put(mode, 1, 1)

      settle_receive(
        {:direct_screen_end, ^agent_id, @target,
         %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope}}
      )

      refute DirectScreenComputerUse.active?(agent_id, session_id, @target)
    end

    test "terminal recovery error (forgetting revision to nil) still releases direct-screen session",
         %{agent_id: agent_id} do
      session_id = "ses1_0000000000000000975"

      {:ok, actor_pid} = InternalSessionFleet.ensure_started(agent_id, session_id)
      settle()

      {:ok, scope, tok} =
        DirectScreenComputerUse.begin_call(agent_id, session_id, @target, :activating)

      :ok = DirectScreenComputerUse.finish_call(tok, :acquired)

      # Remove the agent control record from S3 so round activation fails with a terminal
      # Recovery :error and forgets the actor's cached revision to nil.
      S3.Fake.reset()

      assert {:ok, :created} =
               SalixAgent.deliver(
                 agent_id,
                 %{
                   content: "trigger terminal recovery error",
                   session_id: session_id,
                   role: "user",
                   created_at: SystemsClock.system_time(:second)
                 },
                 source_message_id: "direct-screen:fatal:1"
               )

      settle_receive(
        {:direct_screen_end, ^agent_id, @target,
         %{"environment" => "mac-env", "action" => "end", "session_scope" => ^scope}}
      )

      refute DirectScreenComputerUse.active?(agent_id, session_id, @target)
      assert :sys.get_state(actor_pid).revision == nil
    end
  end

  defp direct_turn(agent, session, seq, flags \\ %{}) do
    task = "cnv1_0000000000000000983"
    source = "qcc:#{seq}"

    origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => task,
      "source_message_id" => source,
      "voice_caller_user_id" => "usr_lin",
      "voice_cua_mode" => true,
      "quick_cua_direct" => true
    }

    assert {:ok, :committed, _} =
             SalixAgent.AgentActor.SessionDelivery.stage(agent, %{
               source_message_id: source,
               payload: %{
                 role: "user",
                 session_id: session,
                 content: "Inspect Calendar",
                 trusted_origin: Map.merge(origin, flags)
               },
               conversation_source: %{
                 "conversation_id" => task,
                 "participant_id" => "ptp1_0000000000000000983",
                 "generation" => session,
                 "start_seq" => 0,
                 "seq" => seq
               },
               activate_on_admission: true
             })

    settle()
  end

  defp put_or_delete_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp put_or_delete_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
