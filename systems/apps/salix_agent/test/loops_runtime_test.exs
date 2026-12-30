defmodule SalixAgent.LoopsRuntimeTest do
  @moduledoc """
  Background Loops against the real spinfoam child: a Loop compiled with the
  BPF toolchain is created, adopted onto this node, wakes its Session through
  `agent.notify`, checkpoints, exits, restarts from its checkpoint, receives
  and acks events, is refused a capability outside the allowlist, and is unloaded when
  its Agent's Server goes away. Fixtures are compiled by the Host's embedded
  compiler; skipped where the pinned binary is absent.
  """
  require SystemsRuntime.Proc
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentWorkspace, Fleet, InternalSession, InternalSessionStore, Loops}
  alias SalixAgent.Loops.Host
  alias SalixAgent.SpinfoamFixture
  alias SalixAgent.LLM.Mock
  alias SalixStore.Loops, as: Store
  alias SalixStore.S3.Fake

  defmodule ReadSeam do
    @moduledoc """
    The IM provider seam with the production Feishu, Lark and internal
    manuals and the reads a Worker holds. A Feishu read answers with a page
    whose JSON grows past 16 KiB once encoded again; a Lark read with a small
    compact page. Each call is reported to the test.
    """
    @behaviour SalixAgent.Tools.ImRouter

    @connects [
      %{"connect_id" => "internal", "provider" => "internal"},
      %{"connect_id" => "fs1", "provider" => "feishu"},
      %{"connect_id" => "lk1", "provider" => "lark"}
    ]

    @impl true
    def list_connects(_agent_id), do: {:ok, @connects}

    @impl true
    def list_connects(_agent_id, _context), do: {:ok, @connects}

    @impl true
    def provider_manual(provider), do: SalixIM.Provider.Manuals.manual(provider)

    @impl true
    def builtin_provider_manual(provider), do: SalixIM.Provider.Manuals.manual(provider)

    @impl true
    def provider_manual(provider, _agent_id, _context) do
      with {:ok, manual} <- provider_manual(provider),
           do:
             {:ok,
              Map.update!(manual, "apis", &Enum.filter(&1, fn api -> api["safety"] == "read" end))}
    end

    @impl true
    def call_api(_agent_id, provider, api, args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :test}),
        {:provider_call, provider, api, args["params"]}
      )

      {:ok, page(provider)}
    end

    def page("feishu"),
      do: %{
        "messages" => [%{"message_id" => "om_1", "text" => String.duplicate(~s(说"了\\), 1_200)}]
      }

    def page("lark") do
      %{
        "messages" => [
          %{
            "message_id" => "om_1",
            "update_time" => "1700000060000",
            "updated" => true,
            "deleted" => false
          }
        ],
        "has_more" => false,
        "next_page_token" => ""
      }
    end
  end

  defmodule PagePlug do
    @moduledoc "A page whose head stays while its tail drifts in length."
    @behaviour Plug

    def head, do: "<h1>release v42</h1>" <> String.duplicate("a", 4_076)

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts),
      do: Plug.Conn.send_resp(conn, 200, head() <> String.duplicate("t", 71_695 - 4_096))
  end

  @moduletag :spinfoam
  @moduletag skip:
               if(SpinfoamFixture.available?(),
                 do: false,
                 else: "spinfoam binary unavailable"
               )

  setup tags do
    SalixAgent.TestSupport.stop_all_agents()
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_store, :s3_backend, Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)
    SalixAgent.TestSupport.configure_control_fixtures!()

    if SystemsRuntime.Proc.whereis(Fake), do: Fake.reset(), else: start_supervised!(Fake)

    case start_supervised(Mock) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    Mock.script([])
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM agent_loop_acks) DELETE FROM agent_loops")

    assert %{available: true} = await(fn -> Host.status() end, &match?(%{available: true}, &1))

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      restore(:salix_store, :s3_backend, prev_store)
      restore(:salix_agent, :llm, prev_llm)
    end)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    role = if tags[:router], do: "router", else: "worker"
    agent = SalixAgent.TestSupport.create_control_agent!(agent_id, %{"role" => role})

    session_id =
      if tags[:router], do: agent["router_session_id"], else: SalixStore.Ids.new_session_id()

    {:ok, _} = SalixAgent.TestSupport.SessionFixture.commit(agent_id, session_id, [])
    {:ok, _server} = Fleet.ensure_started(agent_id, create: false)
    :ok = Fleet.await_ownership_installed(agent_id)

    {:ok,
     agent_id: agent_id,
     session_id: session_id,
     ctx: %{agent_id: agent_id, session_id: session_id, role: role}}
  end

  defmodule ReflectionOwner do
    def loop_worker(_),
      do: {:ok, SystemsRuntime.fetch_env!(:salix_agent, :reflection_test_session)}

    def loop_wake(_, _, _), do: {:ok, :skipped}
    def loop_ended(_, _), do: :ok
  end

  test "a pending preset gets a real read-only program once and stays paused or ended", %{
    ctx: ctx
  } do
    for key <- [:reflection_test_session, :loop_task_owner_mod] do
      old = SystemsRuntime.get_env(:salix_agent, key)
      on_exit(fn -> restore(:salix_agent, key, old) end)
    end

    SystemsRuntime.put_env(:salix_agent, :reflection_test_session, ctx.session_id)
    SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, ReflectionOwner)
    {:ok, agent} = SalixAgent.Control.get(ctx.agent_id)
    group = agent["group_id"]
    task = "cnv_reflection"

    assert {:ok, %{"loop_id" => id}} =
             Loops.request_task_loop(%{
               "agent_id" => ctx.agent_id,
               "group_id" => group,
               "tenant_id" => agent["tenant_id"],
               "task_conversation_id" => task,
               "trigger" => %{"every_minutes" => 120}
             })

    install = fn -> Loops.install_preset_task_loop(group, task, "2h", "Reflection") end
    previous = SystemsRuntime.get_env(:salix_agent, :loops_max_active_per_agent)

    try do
      SystemsRuntime.put_env(:salix_agent, :loops_max_active_per_agent, 0)
      assert {:error, :quota} = install.()
      assert {:ok, %{"status" => "pending"} = pending} = Store.get(id)
      refute pending["elf_path"]
    after
      restore(:salix_agent, :loops_max_active_per_agent, previous)
    end

    assert {:ok, :installed} = install.()
    assert is_binary(await(fn -> Host.object_for_loop(id) end, &is_binary/1))

    assert {:ok,
            %{"status" => "active", "elf_path" => "/loops/cft-preset-reflection-2h.elf"} = row} =
             Store.get(id)

    assert Loops.read_only?(row)
    assert Loops.creator(row) == "system"
    assert {:ok, :unchanged} = install.()
    assert {:ok, _} = Loops.pause(ctx.agent_id, id)
    assert {:ok, :unchanged} = install.()
    assert {:ok, %{"status" => "paused"}} = Store.get(id)
    assert {:ok, _} = Loops.resume(ctx.agent_id, id)
    assert {:ok, _} = Loops.end_owned(ctx.agent_id, id)
    assert {:ok, :unchanged} = install.()
    assert {:ok, %{"status" => "ended"}} = Store.get(id)

    assert {:error, {:unsupported_cadence, "daily"}} =
             Loops.install_preset_task_loop(group, task, "daily", "Daily reflection")
  end

  test "a compiled Loop selects and checkpoints a source without requesting a model decision", %{
    ctx: ctx
  } do
    SalixAgent.DecideFixture.start_provider()
    loop = create_loop!(ctx, SalixAgent.Decide.example_program(:loop))

    SystemsRuntime.Proc.receive do
      {:decision_request, "/v1/systemone", _, _} -> :ok
    end

    checkpoint =
      await(
        fn -> Loops.get_checkpoint(loop["loop_id"]) end,
        &(&1 == {:ok, %{"source" => "meetings"}})
      )

    assert checkpoint == {:ok, %{"source" => "meetings"}}, inspect(Store.get(loop["loop_id"]))

    assert {:ok, %{"status" => "active"}} = Store.get(loop["loop_id"])
    assert session_messages(ctx) == []
    assert {:ok, _} = Loops.pause(ctx.agent_id, loop["loop_id"])
  end

  test "accepted events survive guest replacement and stale acknowledgements cannot discard them",
       %{ctx: ctx} do
    loop = create_loop!(ctx, SpinfoamFixture.event_program())
    id = loop["loop_id"]
    assert is_binary(await(fn -> Host.object_for_loop(id) end, &is_binary/1))
    {:ok, original} = Store.get(id)
    :ok = SalixAgent.Loops.Reconciler.release_loop(ctx.agent_id, id)

    event = %{
      "event_id" => "retained",
      "topic" => "mail",
      "payload" => %{"message_id" => "mail-1"}
    }

    assert {:ok, %{"accepted" => true}} =
             Store.admit_event(
               original,
               event,
               SystemsClock.system_time(:millisecond),
               32,
               900_000
             )

    assert {:ok, receipt} = Store.get(id)
    assert receipt["pending_events"]["retained"]["payload"] == event["payload"]

    # A replacement incarnation must reject a completion from the retired guest.
    assert {:ok, newer} = Loops.begin_incarnation(id, Atom.to_string(node()), "replacement-test")
    assert newer["incarnation"] > original["incarnation"]
    assert {:error, :stale_incarnation} = Loops.ack_event(id, original["incarnation"], "retained")
    refute Store.acked?(id, "retained")

    SalixAgent.Loops.Reconciler.adopt(ctx.agent_id)
    assert await(fn -> Store.acked?(id, "retained") end, & &1)
    assert {:ok, settled} = Store.get(id)
    assert settled["pending_events"] == %{}
    assert {:ok, %{"duplicate" => true}} = Loops.send_event(ctx.agent_id, id, event)
  end

  test "stopping the Agents ends their adoptions and releases what those loaded", %{ctx: ctx} do
    loop = create_loop!(ctx, SpinfoamFixture.event_program())
    assert is_binary(await(fn -> Host.object_for_loop(loop["loop_id"]) end, &is_binary/1))
    :ok = SalixAgent.Loops.Reconciler.release_loop(ctx.agent_id, loop["loop_id"])

    # One adoption running and one waiting for it, as the Agents stop.
    SalixAgent.Loops.Reconciler.adopt(ctx.agent_id)
    SalixAgent.Loops.Reconciler.adopt(ctx.agent_id)
    SalixAgent.TestSupport.stop_all_agents()

    state = :sys.get_state(SalixAgent.Loops.Reconciler)
    assert state.inflight == %{}
    assert MapSet.size(state.pending) == 0
    assert Host.loop_objects() == %{}
  end

  test "an adoption that outlasts the budget fails the cleanup" do
    reconciler = SalixAgent.Loops.Reconciler
    # No Agent of this id exists: the adoption the test's own Agent may have in
    # flight would otherwise take its pending mark when it ends.
    agent_id = "agt-never-adopted-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    :sys.replace_state(reconciler, &%{&1 | pending: MapSet.put(&1.pending, agent_id)})

    try do
      assert_raise RuntimeError, ~r/#{agent_id}/, fn ->
        SalixAgent.TestSupport.await_adoptions(1)
      end
    after
      :sys.replace_state(reconciler, &%{&1 | pending: MapSet.delete(&1.pending, agent_id)})
    end
  end

  defp create_loop!(ctx, program, config \\ %{}) do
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

  defp session_messages(ctx) do
    case InternalSessionStore.read(ctx.agent_id, ctx.session_id) do
      {:ok, session} -> InternalSession.get(session, :messages)
      _ -> []
    end
  end

  defp message_with_source(ctx, source_id) do
    Enum.find(session_messages(ctx), fn message ->
      to_string(message[:source_message_id] || message["source_message_id"] || "") == source_id
    end)
  end

  defp await(fun, pred, retries \\ 1200), do: do_await(fun, pred, retries, 5)

  defp do_await(fun, pred, retries, sleep_ms) do
    value = fun.()

    cond do
      pred.(value) ->
        value

      retries == 0 ->
        value

      true ->
        SystemsRuntime.Proc.sleep(sleep_ms)
        do_await(fun, pred, retries - 1, min(sleep_ms * 2, 25))
    end
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  test "a compiled Loop reads Feishu and Lark compact pages and a capped HTTP page within 16 KiB",
       %{ctx: ctx} do
    previous =
      Map.new(
        [:im_provider_mod, :http_request_allow_private_hosts],
        &{&1, SystemsRuntime.get_env(:salix_agent, &1)}
      )

    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, ReadSeam)
    SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)
    SystemsRuntime.PersistentTerm.put({ReadSeam, :test}, SystemsRuntime.Proc.self())

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore(:salix_agent, key, value) end)
      SystemsRuntime.PersistentTerm.erase({ReadSeam, :test})
    end)

    server =
      start_supervised!(
        {Bandit,
         plug: PagePlug, port: 0, startup_log: false, thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    program = """
    #include "spinfoam.h"
    static const char FEISHU[] = "{\\"connect_id\\":\\"fs1\\",\\"thread_id\\":\\"omt_1\\",\\"compact\\":true}";
    static const char LARK[] = "{\\"connect_id\\":\\"lk1\\",\\"thread_id\\":\\"omt_1\\",\\"compact\\":true}";
    SF_MAIN sf_i64 main(void) {
      sf_handle next = sf_json_object();
      sf_handle args = sf_json_parse(FEISHU, sizeof(FEISHU) - 1);
      sf_handle reply = sf_host_call("im_api.feishu.get_thread_replies", args, 10000);
      if (reply < 0) return 1;
      sf_handle cut = sf_json_get(reply, "truncated");
      if (cut < 0) return 2;
      sf_json_set(next, "feishu_truncated", cut);
      sf_drop(reply);
      sf_drop(args);
      args = sf_json_parse(LARK, sizeof(LARK) - 1);
      reply = sf_host_call("im_api.lark.get_thread_replies", args, 10000);
      if (reply < 0) return 3;
      sf_handle content = sf_json_get(reply, "content");
      if (content < 0) return 4;
      sf_json_set(next, "lark", content);
      sf_drop(reply);
      sf_drop(args);
      sf_handle config = sf_config();
      sf_handle url = sf_json_get(config, "url");
      if (url < 0) return 5;
      args = sf_json_object();
      sf_json_set(args, "url", url);
      sf_handle cap = sf_json_number(4096);
      sf_json_set(args, "max_response_bytes", cap);
      reply = sf_host_call("web.http_request", args, 30000);
      if (reply < 0) return 6;
      content = sf_json_get(reply, "content");
      if (content < 0) return 7;
      sf_json_set(next, "http", content);
      sf_handle put = sf_json_object();
      sf_json_set(put, "state", next);
      sf_handle stored = sf_host_call("loop.state.put", put, 10000);
      if (stored < 0) return 8;
      for (;;) sf_sleep_ms(60000);
    }
    """

    loop = create_loop!(ctx, program, %{"url" => "http://127.0.0.1:#{port}/page"})
    loop_id = loop["loop_id"]

    record =
      await(
        fn -> elem(Store.get(loop_id), 1) end,
        &(is_map(&1["checkpoint"]) or &1["status"] != "active")
      )

    assert %{"status" => "active", "checkpoint" => checkpoint} = record, inspect(record)
    assert checkpoint["feishu_truncated"] == true

    assert Jason.decode!(checkpoint["lark"]) == ReadSeam.page("lark")

    http = Jason.decode!(checkpoint["http"])
    assert %{"status" => 200, "truncated" => true} = http
    assert http["body_text"] == PagePlug.head()

    assert_received {:provider_call, "feishu", "feishu.get_thread_replies",
                     %{"thread_id" => "omt_1", "compact" => true}}

    assert_received {:provider_call, "lark", "lark.get_thread_replies",
                     %{"thread_id" => "omt_1", "compact" => true}}

    # Each read counted against the Loop's read budget.
    assert {:ok, %{"ifc" => %{"im_read" => %{"window_count" => 2}}}} = Store.get(loop_id)
    assert {:ok, _} = Loops.pause(ctx.agent_id, loop_id)
  end

  test "a compiled Loop that reads past its budget is paused, unloaded, and its Session told once",
       %{ctx: ctx} do
    previous = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, ReadSeam)
    SystemsRuntime.PersistentTerm.put({ReadSeam, :test}, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:salix_agent, :im_provider_mod, previous)
      SystemsRuntime.PersistentTerm.erase({ReadSeam, :test})
    end)

    # Each event makes the guest read once; a refused read leaves it idle.
    program = """
    #include "spinfoam.h"
    static const char READ[] = "{\\"connect_id\\":\\"lk1\\",\\"thread_id\\":\\"omt_1\\",\\"compact\\":true}";
    SF_MAIN sf_i64 main(void) {
      for (;;) {
        sf_handle event = sf_event_next(60000);
        if (event == SF_TIMEOUT) continue;
        if (event < 0) return 1;
        sf_handle args = sf_json_parse(READ, sizeof(READ) - 1);
        sf_handle reply = sf_host_call("im_api.lark.get_thread_replies", args, 10000);
        if (reply < 0) { for (;;) sf_sleep_ms(60000); }
        sf_drop(reply);
        sf_drop(args);
        sf_drop(event);
      }
    }
    """

    loop_id = create_loop!(ctx, program)["loop_id"]
    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))

    # The Loop has read its whole window, and has been limited for an hour.
    now = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      Store.update(loop_id, fn row ->
        window = %{
          "window_start_ms" => now,
          "window_count" => SalixAgent.Loops.im_read_window_limit(),
          "limited_since_ms" => now - :timer.hours(1)
        }

        {:ok, Map.put(row, "ifc", Map.put(row["ifc"] || %{}, "im_read", window))}
      end)

    event = %{"topic" => "poll", "payload" => %{}, "event_id" => "read-1"}
    assert {:ok, %{"accepted" => true}} = Loops.send_event(ctx.agent_id, loop_id, event)

    record = await(fn -> elem(Store.get(loop_id), 1) end, &(&1["status"] == "paused"))
    assert %{"status" => "paused", "paused_by" => "budget"} = record
    assert await(fn -> Host.object_for_loop(loop_id) end, &is_nil/1) == nil

    notice =
      await(fn -> message_with_source(ctx, "loop:#{loop_id}:lifecycle:budget") end, &(&1 != nil))

    assert to_string(notice[:content] || notice["content"]) =~ "paused: read budget exhausted"

    assert Enum.count(
             session_messages(ctx),
             &(to_string(&1[:source_message_id] || "") =~ "loop:#{loop_id}:lifecycle:")
           ) == 1

    refute_received {:provider_call, _, _, _}
  end

  test "a loop wakes its session through agent.notify and the wake is deduplicated", %{ctx: ctx} do
    loop =
      create_loop!(ctx, SpinfoamFixture.notify_once_program("cond-1"))

    loop_id = loop["loop_id"]

    object_id = await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1)
    assert is_binary(object_id)

    message = await(fn -> message_with_source(ctx, "loop:#{loop_id}:cond-1") end, &(&1 != nil))
    assert message, "the loop's notification never reached the session"
    content = to_string(message[:content] || message["content"])
    assert content =~ "threshold crossed"
    assert content =~ "Background loop test loop"

    {:ok, shown} = Loops.get(ctx.agent_id, loop_id)
    assert shown["status"] == "active"
    assert shown["incarnation"] == 1
    assert get_in(shown, ["runtime", "state"]) in ["running", "starting"]

    {:ok, record} = Store.get(loop_id)
    assert record["notify_window_count"] == 1

    assert Enum.count(
             session_messages(ctx),
             &(to_string(&1[:source_message_id] || "") =~ "loop:#{loop_id}:")
           ) == 1
  end

  test "a checkpoint written through loop.state.put is passed back as config.state on reload", %{
    ctx: ctx
  } do
    loop =
      create_loop!(ctx, SpinfoamFixture.checkpoint_program())

    loop_id = loop["loop_id"]

    first = await(fn -> elem(Store.get(loop_id), 1) end, &(&1["status"] == "paused"))
    assert first["exit_code"] == 1
    assert first["checkpoint"] == %{"counter" => 1}

    assert {:ok, %{"status" => "active"}} = Loops.resume(ctx.agent_id, loop_id)

    second =
      await(
        fn -> elem(Store.get(loop_id), 1) end,
        &(&1["status"] == "paused" and &1["exit_code"] == 2)
      )

    assert second["checkpoint"] == %{"counter" => 2}
    # resume retires the old incarnation, adoption records the new load
    assert second["incarnation"] == 3
  end

  test "a loop runs env.exec on the environment and reports its output", %{ctx: ctx} do
    previous = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
    SystemsRuntime.put_env(:salix_agent, :env_dispatch, SalixAgent.LoopEnvDispatchFixture)
    on_exit(fn -> restore(:salix_agent, :env_dispatch, previous) end)
    SalixAgent.LoopEnvDispatchFixture.register()

    loop = create_loop!(ctx, SpinfoamFixture.exec_program("df -h /"))
    loop_id = loop["loop_id"]

    agent_id =
      SystemsRuntime.Proc.receive do
        {:loop_env_exec, agent_id, %{device_id: "dev-1", environment_id: "env-1"}, "df -h /",
         %{"description" => "loop exec"}} ->
          agent_id
      end

    assert agent_id == ctx.agent_id

    message = await(fn -> message_with_source(ctx, "loop:#{loop_id}:exec-done") end, &(&1 != nil))
    assert message != nil
    content = to_string(message[:content] || message["content"])
    assert content =~ "ran: df -h /"
    assert content =~ "\"exit_code\":0"
    assert {:ok, %{"status" => "active"}} = Store.get(loop_id)
  end

  test "a capability outside the loop allowlist is refused and never reaches the tool dispatcher",
       %{ctx: ctx} do
    loop = create_loop!(ctx, SpinfoamFixture.denied_program())
    loop_id = loop["loop_id"]

    record = await(fn -> elem(Store.get(loop_id), 1) end, &(&1["status"] == "paused"))
    # SF_DENIED: spinfoam itself refuses a name outside the allowlist it was
    # loaded with (fs.write_file here) before any host.call is issued; the
    # host's own allowlist check is the second line of defence (loops_test.exs).
    assert record["exit_code"] == -4
  end

  test "events reach the guest, are acked, and duplicates are reported", %{ctx: ctx} do
    loop =
      create_loop!(ctx, SpinfoamFixture.event_program())

    loop_id = loop["loop_id"]
    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))

    event = %{"topic" => "deploy", "payload" => %{"kind" => "deploy"}, "event_id" => "e1"}

    assert {:ok, %{"accepted" => true, "duplicate" => false}} =
             Loops.send_event(ctx.agent_id, loop_id, event)

    assert await(fn -> Store.acked?(loop_id, "e1") end, & &1)
    assert await(fn -> message_with_source(ctx, "loop:#{loop_id}:evt") end, &(&1 != nil))

    assert {:ok, %{"duplicate" => true}} = Loops.send_event(ctx.agent_id, loop_id, event)

    assert {:error, {:invalid_event, "topic"}} =
             Loops.send_event(ctx.agent_id, loop_id, %{"payload" => %{}})
  end

  test "a release that arrives during an adoption unloads what the adoption loads", %{ctx: ctx} do
    alias SalixAgent.Loops.Reconciler

    loop_id = create_loop!(ctx, SpinfoamFixture.event_program())["loop_id"]
    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))
    :ok = Reconciler.release_loop(ctx.agent_id, loop_id)

    # The Reconciler starts the adoption task before it takes the release.
    Reconciler.adopt(ctx.agent_id)
    :ok = Reconciler.release(ctx.agent_id)

    assert await(fn -> :sys.get_state(Reconciler).inflight end, &(&1 == %{})) == %{}
    assert is_nil(Host.object_for_loop(loop_id))
  end

  test "a replaced Server keeps the object an adoption loads while the old one goes down", %{
    ctx: ctx
  } do
    alias SalixAgent.Loops.Reconciler

    loop_id = create_loop!(ctx, SpinfoamFixture.idle_program())["loop_id"]
    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))
    :ok = Reconciler.release_loop(ctx.agent_id, loop_id)
    {:ok, released} = Store.get(loop_id)

    # The Reconciler takes, in order: an adoption, the old Server's exit and
    # the new Server's adoption.
    :ok = :sys.suspend(Reconciler)
    Reconciler.adopt(ctx.agent_id)
    :ok = Fleet.stop_existing(ctx.agent_id)
    {:ok, _server} = Fleet.ensure_started(ctx.agent_id, create: false)
    :ok = :sys.resume(Reconciler)
    :ok = Fleet.await_ownership_installed(ctx.agent_id)

    assert await(fn -> :sys.get_state(Reconciler).inflight end, &(&1 == %{})) == %{}
    object_id = Host.object_for_loop(loop_id)
    assert is_binary(object_id)
    {:ok, record} = Store.get(loop_id)
    assert record["object_id"] == object_id
    assert record["incarnation"] == released["incarnation"] + 1
  end

  test "an adoption after the Server stopped loads nothing", %{ctx: ctx} do
    alias SalixAgent.Loops.Reconciler

    loop_id = create_loop!(ctx, SpinfoamFixture.idle_program())["loop_id"]
    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))
    :ok = Reconciler.release_loop(ctx.agent_id, loop_id)

    # The Reconciler takes the adoption after the Server is gone; the
    # ownership cell still names this node.
    :ok = :sys.suspend(Reconciler)
    Reconciler.adopt(ctx.agent_id)
    :ok = Fleet.stop_existing(ctx.agent_id)
    :ok = :sys.resume(Reconciler)

    assert await(fn -> :sys.get_state(Reconciler).inflight end, &(&1 == %{})) == %{}
    assert is_nil(Host.object_for_loop(loop_id))
  end

  test "pause unloads the object, resume reloads it at a new incarnation", %{ctx: ctx} do
    loop =
      create_loop!(ctx, SpinfoamFixture.notify_once_program("p"))

    loop_id = loop["loop_id"]
    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))

    assert {:ok, %{"status" => "paused", "paused_by" => "user"}} =
             Loops.pause(ctx.agent_id, loop_id)

    assert is_nil(Host.object_for_loop(loop_id))

    assert {:ok, %{"status" => "active"}} = Loops.resume(ctx.agent_id, loop_id)
    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))
    {:ok, record} = Store.get(loop_id)
    assert record["incarnation"] == 3

    assert :ok = Loops.delete(ctx.agent_id, loop_id)
    assert is_nil(Host.object_for_loop(loop_id))
    assert {:error, :not_found} = Store.get(loop_id)
  end

  test "an active loop keeps its agent resident past the park timeout and still notifies", %{
    ctx: ctx
  } do
    # Create the active Loop before starting the short idle grace. Compiling
    # its fixture can exceed 300 ms, when an empty Server may correctly stop.
    loop = create_loop!(ctx, SpinfoamFixture.delayed_notify_program(1_500, "late"))
    loop_id = loop["loop_id"]

    :ok = Fleet.stop_existing(ctx.agent_id)
    {:ok, server} = Fleet.ensure_started(ctx.agent_id, create: false, park_ms: 300)
    :ok = Fleet.await_ownership_installed(ctx.agent_id)

    # An adoption from before the restart can load an object that the release
    # of the old Server then replaces: take the object once adoption settled.
    {object_id, _inflight} =
      await(
        fn ->
          {Host.object_for_loop(loop_id), :sys.get_state(SalixAgent.Loops.Reconciler).inflight}
        end,
        &match?({object, inflight} when is_binary(object) and inflight == %{}, &1)
      )

    # Without Loop retention, this Server stops before the guest's timer fires.
    assert is_binary(object_id)

    message = await(fn -> message_with_source(ctx, "loop:#{loop_id}:late") end, &(&1 != nil))
    assert message, "the loop's delayed notification never reached the session"
    assert SystemsRuntime.Proc.alive?(server)
    assert [{^server, _}] = Registry.lookup(SalixAgent.Registry, ctx.agent_id)
    assert Host.object_for_loop(loop_id) == object_id

    {:ok, record} = Store.get(loop_id)
    assert record["status"] == "active"
    assert record["object_id"] == object_id
  end

  for observe_after_recovery <- [false, true] do
    test "server stop unloads its native object with recovery observed #{if observe_after_recovery, do: "before", else: "after"} cleanup",
         %{ctx: ctx} do
      loop = create_loop!(ctx, SpinfoamFixture.idle_program())
      loop_id = loop["loop_id"]
      old_object = await_adopted(loop_id)
      assert is_binary(old_object)
      old_ref = Map.fetch!(Host.loop_objects(), old_object)
      assert [{old_owner, _}] = Registry.lookup(SalixAgent.Registry, ctx.agent_id)

      :ok = Fleet.stop_existing(ctx.agent_id)
      refute SystemsRuntime.Proc.alive?(old_owner)

      unless unquote(observe_after_recovery), do: assert_object_unloaded(old_object)

      # A periodic sweep may already have recovered the active Loop. Drive
      # the same recovery explicitly without requiring a transient nil mapping.
      SystemsRuntime.Proc.send(SalixAgent.Loops.Reconciler, :sweep)
      :sys.get_state(SalixAgent.Loops.Reconciler)

      new_object =
        await(
          fn -> Host.object_for_loop(loop_id) end,
          &(is_binary(&1) and &1 != old_object)
        )

      assert is_binary(new_object) and new_object != old_object
      assert_object_unloaded(old_object)
      refute Map.has_key?(Host.loop_objects(), old_object)
      assert [{new_owner, _}] = Registry.lookup(SalixAgent.Registry, ctx.agent_id)
      refute new_owner == old_owner

      record = await(fn -> elem(Store.get(loop_id), 1) end, &(&1["object_id"] == new_object))
      assert record["status"] == "active"
      assert record["incarnation"] == old_ref.incarnation + 1
      assert record["object_id"] == new_object

      # A late terminal callback from the released incarnation cannot pause
      # the replacement or clear its native object identity.
      :ok =
        SalixAgent.Loops.Reconciler.object_terminal(old_ref, old_object, %{
          "state" => "exited",
          "outcome" => %{"exit_code" => 0}
        })

      assert {:ok, retained} = Store.get(loop_id)

      assert Map.take(retained, ~w(status incarnation object_id)) ==
               Map.take(record, ~w(status incarnation object_id))
    end
  end

  # The clock-driven span of the outage is in `loops_agent_outage_test.exs`.
  test "a Loop whose Agent read misses reloads when the Agent is back and reaches the Worker", %{
    ctx: ctx
  } do
    loop_id = stranded_event_loop!(ctx)
    before = hide_agent!(ctx.agent_id)

    assert {:error, :not_found} = Fleet.ensure_started(ctx.agent_id, create: false)

    sweep()
    assert %{"status" => "active", "paused_by" => nil} = elem(Store.get(loop_id), 1)

    restore_agent!(ctx.agent_id)
    sweep()

    assert is_binary(await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1))
    assert %{"status" => "active", "incarnation" => incarnation} = elem(Store.get(loop_id), 1)
    assert incarnation > before["incarnation"]

    event = %{"topic" => "deploy", "payload" => %{"kind" => "deploy"}, "event_id" => "after"}

    assert {:ok, %{"accepted" => true}} = Loops.send_event(ctx.agent_id, loop_id, event)
    assert await(fn -> message_with_source(ctx, "loop:#{loop_id}:evt") end, &(&1 != nil))
    refute message_with_source(ctx, "loop:#{loop_id}:lifecycle:undeliverable")
  end

  test "do_adopt evicts a stale-incarnation resident object and loads the new incarnation", %{
    ctx: ctx
  } do
    elf = SpinfoamFixture.compile!(SalixAgent.Loops.Reflection.program())
    path = "/loops/reflect-evict-#{SystemsRuntime.Proc.unique_integer([:positive])}.elf"
    {:ok, event} = AgentWorkspace.prepare_write(ctx.agent_id, path, elf)
    {:ok, _} = AgentWorkspace.seed_operation(ctx.agent_id, "runtime-test:" <> path, %{}, [event])

    {:ok, created} =
      Loops.create(ctx, %{
        "path" => path,
        "name" => "reflection evict test",
        "every_minutes" => 120
      })

    loop_id = created["loop_id"]

    obj1 = await(fn -> Host.object_for_loop(loop_id) end, &is_binary/1)
    {:ok, row1} = Store.get(loop_id)
    inc1 = row1["incarnation"]

    # Simulate a cross-node update_trigger (DB bumps incarnation without local release_loop).
    now = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      Store.update(loop_id, fn row ->
        {:ok,
         Map.merge(row, %{
           "trigger" => %{"every_minutes" => 30},
           "next_run_at" => now + 30 * 60_000,
           "incarnation" => inc1 + 1,
           "object_id" => nil,
           "updated_at" => now
         })}
      end)

    SalixAgent.Loops.Reconciler.adopt(ctx.agent_id)

    assert_object_unloaded(obj1)

    obj2 =
      await(
        fn -> Host.object_for_loop(loop_id) end,
        &(is_binary(&1) and &1 != obj1)
      )

    assert obj2 != obj1
    row2 = await(fn -> elem(Store.get(loop_id), 1) end, &(&1["object_id"] == obj2))
    assert row2["incarnation"] > inc1
    assert row2["object_id"] == obj2
  end

  # An Agent Server gone with its node, as during a Pod replacement.
  defp stranded_event_loop!(ctx) do
    loop_id = create_loop!(ctx, SpinfoamFixture.event_program())["loop_id"]
    object = await_adopted(loop_id)
    :ok = Fleet.stop_existing(ctx.agent_id)
    assert_object_unloaded(object)
    loop_id
  end

  defp await_adopted(loop_id) do
    {object_id, _inflight} =
      await(
        fn ->
          {Host.object_for_loop(loop_id), :sys.get_state(SalixAgent.Loops.Reconciler).inflight}
        end,
        &match?({object, inflight} when is_binary(object) and inflight == %{}, &1)
      )

    object_id
  end

  # The Agent row absent from the online store, while its Sessions remain.
  defp hide_agent!(agent_id) do
    {:ok, loop} =
      SalixStore.Repo.transaction(fn ->
        SalixStore.Repo.query!("SET LOCAL session_replication_role = replica")

        SalixStore.Repo.query!(
          "CREATE TABLE IF NOT EXISTS hidden_salix_agents (LIKE salix_agents)"
        )

        SalixStore.Repo.query!(
          "INSERT INTO hidden_salix_agents SELECT * FROM salix_agents WHERE agent_id = $1",
          [agent_id]
        )

        SalixStore.Repo.query!("DELETE FROM salix_agents WHERE agent_id = $1", [agent_id])
        {:ok, [record]} = Store.list_active_stranded([], 1)
        record
      end)

    on_exit(fn -> SalixStore.Repo.query!("DROP TABLE IF EXISTS hidden_salix_agents") end)
    loop
  end

  defp restore_agent!(agent_id) do
    SalixStore.Repo.query!(
      "INSERT INTO salix_agents SELECT * FROM hidden_salix_agents WHERE agent_id = $1",
      [agent_id]
    )
  end

  defp sweep do
    SystemsRuntime.Proc.send(SalixAgent.Loops.Reconciler, :sweep)
    :sys.get_state(SalixAgent.Loops.Reconciler)
  end

  defp assert_object_unloaded(object_id) do
    assert {:error, %{"kind" => "OBJECT_NOT_FOUND"}} =
             await(
               fn -> Host.object_get(object_id) end,
               &match?({:error, %{"kind" => "OBJECT_NOT_FOUND"}}, &1)
             )
  end
end
