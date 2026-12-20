defmodule SalixAgent.LoopsTransientResilienceRuntimeTest do
  @moduledoc """
  Real spinfoam + Reconciler + Host + DependencyJob regression tests for
  product-adapter boot deferral and transient DependencyJob crash recovery.
  """
  require SystemsRuntime.Proc
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{AgentWorkspace, Fleet, Loops, SpinfoamFixture}
  alias SalixAgent.Loops.{Host, Reconciler}
  alias SalixStore.Loops, as: Store
  alias SalixStore.S3.Fake

  defmodule BootPinnedAdapter do
    @moduledoc "Product adapter that pins a dynamic MCP read tool and notifies the test on authorize."

    def pinned_tools(_row), do: ["mcp.slack_boot_read"]

    def authorize(_row, capability, _args) do
      if pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test}) do
        SystemsRuntime.Proc.send(pid, {:boot_pinned_authorized, capability})
      end

      :ok
    end

    def deliver(_row, _content, _dedup, _origin), do: {:ok, :created}
  end

  defmodule CrashingNotifyAdapter do
    @moduledoc "Product adapter that raises a configured exception on agent.notify to exercise DependencyJob/Host crash handling."

    def configure(mode) do
      ref = :atomics.new(1, signed: true)
      :atomics.put(ref, 1, 0)
      SystemsRuntime.PersistentTerm.put({__MODULE__, :config}, {mode, ref})
      ref
    end

    def calls(ref), do: :atomics.get(ref, 1)

    def pinned_tools(_row), do: []

    def authorize(%{"status" => "active"}, "agent.notify", _args) do
      {mode, ref} = SystemsRuntime.PersistentTerm.get({__MODULE__, :config})
      attempt = :atomics.add_get(ref, 1, 1)

      case {mode, attempt} do
        {:db_once, 1} ->
          raise DBConnection.ConnectionError,
            message: "connection not available and request was dropped from queue after 101ms"

        {:runtime_always, _} ->
          raise RuntimeError, "unexpected adapter bug"

        _ ->
          :ok
      end
    end

    def authorize(_row, _capability, _args), do: :ok
    def deliver(_row, _content, _dedup, _origin), do: {:ok, :created}
  end

  @moduletag :spinfoam
  @moduletag skip:
               if(SpinfoamFixture.available?(),
                 do: false,
                 else: "spinfoam binary unavailable"
               )

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_adapter = SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter)
    SystemsRuntime.put_env(:salix_store, :s3_backend, Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SalixAgent.TestSupport.configure_control_fixtures!()

    if SystemsRuntime.Proc.whereis(Fake), do: Fake.reset(), else: start_supervised!(Fake)

    case start_supervised(SalixAgent.LLM.Mock) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    SalixAgent.LLM.Mock.script([])
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM agent_loop_acks) DELETE FROM agent_loops")

    assert %{available: true} =
             settle_until(fn ->
               case Host.status() do
                 %{available: true} = status -> status
                 _ -> nil
               end
             end)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.PersistentTerm.erase({BootPinnedAdapter, :test})
      SystemsRuntime.PersistentTerm.erase({CrashingNotifyAdapter, :config})
      restore(:salix_store, :s3_backend, prev_store)
      restore(:salix_agent, :llm, prev_llm)
      restore(:salix_agent, :loop_authorization_adapter, prev_adapter)
    end)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id, %{"role" => "worker"})
    session_id = SalixStore.Ids.new_session_id()
    {:ok, _server} = Fleet.ensure_started(agent_id, create: false)
    :ok = Fleet.await_ownership_installed(agent_id)

    {:ok, ctx: %{agent_id: agent_id, session_id: session_id, role: "worker"}}
  end

  test "a product watch waits for loop_authorization_adapter before loading so its pinned dynamic tool is usable",
       %{ctx: ctx} do
    SystemsRuntime.PersistentTerm.put({BootPinnedAdapter, :test}, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, nil)

    program = """
    #include "spinfoam.h"
    static const char EMPTY[] = "{}";
    SF_MAIN sf_i64 main(void) {
      sf_handle args = sf_json_parse(EMPTY, sizeof(EMPTY) - 1);
      sf_handle reply = sf_host_call("mcp.slack_boot_read", args, 10000);
      sf_drop(args);
      if (reply >= 0) sf_drop(reply);
      for (;;) sf_sleep_ms(60000);
    }
    """

    loop =
      create_loop!(ctx, program, %{
        "comma_proactive" => %{"workspace_id" => "ws1", "user_id" => "u1"}
      })

    loop_id = loop["loop_id"]

    assert settle_until(fn -> :sys.get_state(Reconciler).inflight == %{} end)
    assert is_nil(Host.object_for_loop(loop_id))
    assert {:ok, %{"status" => "active", "incarnation" => 0}} = Store.get(loop_id)

    # Registering the adapter and adopting local Agents loads the guest with the pinned MCP tool.
    SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, BootPinnedAdapter)
    Reconciler.adopt_local()

    assert is_binary(settle_until(fn -> Host.object_for_loop(loop_id) end))

    SystemsRuntime.Proc.receive do
      {:boot_pinned_authorized, "mcp.slack_boot_read"} -> :ok
    end

    assert {:ok, %{"status" => "active", "incarnation" => 1}} = Store.get(loop_id)
    assert {:ok, _} = Loops.pause(ctx.agent_id, loop_id)
  end

  test "real DependencyJob DBConnection crash restarts the Loop while RuntimeError pauses it", %{
    ctx: ctx
  } do
    SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, CrashingNotifyAdapter)

    program = """
    #include "spinfoam.h"
    static const char WAKE[] = "{\\"content\\":\\"ping\\",\\"dedup_key\\":\\"crash-test\\"}";
    SF_MAIN sf_i64 main(void) {
      sf_handle args = sf_json_parse(WAKE, sizeof(WAKE) - 1);
      sf_handle reply = sf_host_call("agent.notify", args, 10000);
      sf_drop(args);
      if (reply < 0) return 2;
      sf_drop(reply);
      for (;;) sf_sleep_ms(60000);
    }
    """

    # 1. Raised DBConnection.ConnectionError inside DependencyJob -> Host formats tuple crash -> Reconciler restarts.
    db_ref = CrashingNotifyAdapter.configure(:db_once)

    db_loop =
      create_loop!(ctx, program, %{
        "comma_proactive" => %{"workspace_id" => "ws1", "user_id" => "u1"}
      })

    db_id = db_loop["loop_id"]

    recovered =
      settle_until(fn ->
        case Store.get(db_id) do
          {:ok, %{"status" => "active", "restart_count" => 1, "run_count" => 1} = row} -> row
          _ -> nil
        end
      end)

    assert recovered["incarnation"] == 2
    assert recovered["failure"] =~ "capability crashed: {%DBConnection.ConnectionError{"
    assert CrashingNotifyAdapter.calls(db_ref) == 2
    assert {:ok, _} = Loops.pause(ctx.agent_id, db_id)

    # 2. Control: raised RuntimeError is NOT transient -> pauses with paused_by "exited" and restart_count 0.
    rt_ref = CrashingNotifyAdapter.configure(:runtime_always)

    rt_loop =
      create_loop!(ctx, program, %{
        "comma_proactive" => %{"workspace_id" => "ws1", "user_id" => "u1"}
      })

    rt_id = rt_loop["loop_id"]

    paused =
      settle_until(fn ->
        case Store.get(rt_id) do
          {:ok, %{"status" => "paused", "paused_by" => "exited"} = row} -> row
          _ -> nil
        end
      end)

    assert paused["incarnation"] == 1
    assert paused["exit_code"] == 2
    assert paused["restart_count"] == 0
    assert paused["failure"] =~ "capability crashed: {%RuntimeError{"
    assert CrashingNotifyAdapter.calls(rt_ref) == 1
  end

  defp create_loop!(ctx, program, config) do
    elf = SpinfoamFixture.compile!(program)
    path = "/loops/#{SystemsRuntime.Proc.unique_integer([:positive])}.elf"
    {:ok, event} = AgentWorkspace.prepare_write(ctx.agent_id, path, elf)
    {:ok, _} = AgentWorkspace.seed_operation(ctx.agent_id, "runtime-test:" <> path, %{}, [event])

    {:ok, loop} =
      Loops.create(ctx, %{
        "path" => path,
        "name" => "test loop",
        "config" => config
      })

    loop
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
