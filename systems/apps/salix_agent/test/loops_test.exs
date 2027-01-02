defmodule SalixAgent.LoopsTest do
  @moduledoc """
  Background Loop domain rules over the durable row, independent of the
  spinfoam child: quotas, the closed capability allowlist, the notification and
  restart budgets, incarnation fencing, archive pause and unarchive resume.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{AgentWorkspace, Loops}
  alias SalixAgent.Loops.{Capabilities, Host, Reconciler}
  alias SalixStore.Loops, as: Store
  alias SalixStore.S3.Fake

  defmodule LoopHttpPlug do
    @moduledoc "A Bandit plug that delegates to the function it was started with."
    @behaviour Plug
    @impl true
    def init(fun), do: fun
    @impl true
    def call(conn, fun), do: fun.(conn)
  end

  defmodule OwnerProbe do
    @moduledoc "The Task owner port, forwarding each report to the test."
    @behaviour SalixAgent.Loops.TaskOwner

    @impl true
    def loop_worker(_loop), do: {:error, :task_worker_missing}

    @impl true
    def loop_wake(loop, payload, source) do
      cond do
        String.ends_with?(source, ":skip") ->
          {:ok, :skipped}

        String.ends_with?(source, ":duplicate") ->
          {:ok, :duplicate}

        String.ends_with?(source, ":gone") ->
          {:error, :not_found}

        true ->
          tell({:loop_woke, loop, %{"source_id" => source, "content" => payload[:content]}})
          {:ok, :created}
      end
    end

    @impl true
    def loop_ended(loop, fact), do: tell({:loop_ended, loop, fact})

    defp tell(message) do
      SystemsRuntime.Proc.send(SystemsRuntime.PersistentTerm.get({__MODULE__, :test}), message)
      :ok
    end
  end

  defmodule DeviceDispatch do
    @moduledoc "Device reads for a pause that waits on one device."
    def get_device(_agent_id, "dev_gone"), do: {:error, :not_found}

    def get_device(_agent_id, device_id) do
      status =
        case SystemsRuntime.PersistentTerm.get({__MODULE__, :status}) do
          read when is_function(read) -> read.()
          status -> status
        end

      {:ok, %{"device_id" => device_id, "status" => status}}
    end
  end

  defmodule FlakyStore do
    @moduledoc "Delegates to SalixStore.Loops after failing the first N calls with :unavailable."
    alias SalixStore.Loops, as: Real

    def configure(fail_count) do
      ref = :atomics.new(2, signed: true)
      :atomics.put(ref, 1, fail_count)
      :atomics.put(ref, 2, 0)
      SystemsRuntime.PersistentTerm.put({__MODULE__, :state}, ref)
      ref
    end

    def attempts(ref), do: :atomics.get(ref, 2)

    def get(loop_id), do: maybe_fail(fn -> Real.get(loop_id) end)
    def update(loop_id, fun), do: maybe_fail(fn -> Real.update(loop_id, fun) end)

    def settle_event(loop_id, incarnation, event_id, now),
      do: maybe_fail(fn -> Real.settle_event(loop_id, incarnation, event_id, now) end)

    defp maybe_fail(fun) do
      ref = SystemsRuntime.PersistentTerm.get({__MODULE__, :state})
      :atomics.add(ref, 2, 1)

      if :atomics.sub_get(ref, 1, 1) >= 0 do
        {:error, :unavailable}
      else
        fun.()
      end
    end
  end

  defmodule CommitThenFailStore do
    @moduledoc "Commits Store.update first, then returns {:error, :unavailable} to simulate a lost commit ack."
    alias SalixStore.Loops, as: Real

    def reset do
      ref = :atomics.new(1, signed: true)
      :atomics.put(ref, 1, 0)
      SystemsRuntime.PersistentTerm.put({__MODULE__, :attempts}, ref)
      ref
    end

    def attempts(ref), do: :atomics.get(ref, 1)

    def get(loop_id), do: Real.get(loop_id)

    def update(loop_id, fun) do
      ref = SystemsRuntime.PersistentTerm.get({__MODULE__, :attempts})
      :atomics.add(ref, 1, 1)
      _ = Real.update(loop_id, fun)
      {:error, :unavailable}
    end
  end

  defmodule DedupDeliveryProbe do
    @moduledoc "Product delivery seam that records seen dedup keys and returns :duplicate on replay."
    def reset do
      {:ok, agent} = Agent.start_link(fn -> MapSet.new() end)
      SystemsRuntime.PersistentTerm.put({__MODULE__, :seen}, agent)
      agent
    end

    def authorize(_row, _capability, _args), do: :ok

    def deliver(_row, _content, "unrecorded-duplicate", _origin), do: {:ok, :duplicate}

    def deliver(_row, _content, dedup, _origin) do
      agent = SystemsRuntime.PersistentTerm.get({__MODULE__, :seen})

      Agent.get_and_update(agent, fn seen ->
        if MapSet.member?(seen, dedup),
          do: {{:ok, :duplicate}, seen},
          else: {{:ok, :created}, MapSet.put(seen, dedup)}
      end)
    end
  end

  defmodule DeliveryProbe do
    @moduledoc """
    The product delivery seam in place of a Session: the dedup key picks the
    ledger's answer.
    """
    def authorize(_row, _capability, _args), do: :ok
    def deliver(_row, _content, "duplicate", _origin), do: {:ok, :duplicate}
    def deliver(_row, _content, "gone", _origin), do: {:error, :not_found}
    def deliver(_row, _content, _dedup, _origin), do: {:ok, :created}
  end

  defmodule PinnedAdapter do
    @moduledoc "Authorization adapter that pins a dynamic MCP read tool."

    def authorize(_row, capability, _args) do
      if pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test}),
        do: send(pid, {:pinned_authorize, capability})

      :ok
    end

    def pinned_tools(_row), do: ["mcp.custom_read"]
    def deliver(_row, _content, _dedup, _origin), do: {:ok, :created}
  end

  test "a Collaborative Task Worker's Loop reaches no tool its Worker may not call", %{
    ctx: ctx,
    sha: sha
  } do
    private = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
    SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)
    on_exit(fn -> restore(:salix_agent, :http_request_allow_private_hosts, private) end)

    owner = self()

    plug = fn conn ->
      send(owner, :loop_http_sent)
      Plug.Conn.send_resp(conn, 200, "ok")
    end

    server =
      start_supervised!(
        {Bandit,
         plug: {LoopHttpPlug, plug},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    args = %{"url" => "http://127.0.0.1:#{port}/"}

    worker = SalixAgent.TestSupport.new_agent_id()

    SalixAgent.TestSupport.create_control_agent!(worker, %{
      "role" => "worker",
      "purpose" => SalixAgent.CollaborationPolicy.purpose()
    })

    collaboration = SalixAgent.CollaborationPolicy.purpose()
    assert {:ok, %{"purpose" => ^collaboration}} = SalixAgent.Control.get(worker)
    :ok = put_file!(worker, "/loops/main.elf", <<0x7F, ?E, ?L, ?F, 1, 2, 3>>)
    loop = create!(%{ctx | agent_id: worker}, sha) |> loop_ref()
    assert loop.agent_id == worker

    # `web.http_request` is a Loop capability, but not one of the Worker's: the
    # Loop's call is refused, and nothing is sent.
    assert {:error, _refused} = Capabilities.call(loop, "web.http_request", args)
    refute_received :loop_http_sent

    # The same call from an ordinary Agent's Loop goes out.
    ordinary = create!(ctx, sha) |> loop_ref()
    assert {:ok, _} = Capabilities.call(ordinary, "web.http_request", args)
    assert_received :loop_http_sent

    # The call reads its Group for its policies: with the Group record
    # unreadable or gone nothing goes out, and the Loop stays active.
    group_key = SalixStore.Keys.ctl_group(SalixStore.Ids.group_id_from_agent!(ctx.agent_id))
    Fake.blackhole({:fail, 503, :get, group_key})
    assert {:error, _refused} = Capabilities.call(ordinary, "web.http_request", args)
    Fake.clear_blackhole()
    port = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    # This port has no Group record at all.
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, SalixAgent.GroupContext.None)
    assert {:error, _refused} = Capabilities.call(ordinary, "web.http_request", args)
    restore(:salix_agent, :group_context_mod, port)
    refute_received :loop_http_sent
    assert {:ok, %{"status" => "active"}} = Store.get(ordinary.loop_id)
  end

  @elf <<0x7F, ?E, ?L, ?F, 1, 2, 3>>

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    put_probes!()
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_agent_max = SystemsRuntime.get_env(:salix_agent, :loops_max_active_per_agent)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_store, :s3_backend, Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()
    if SystemsRuntime.Proc.whereis(Fake), do: Fake.reset(), else: start_supervised!(Fake)
    start_supervised!(SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SalixStore.Repo.query!("DELETE FROM agent_loop_acks")
    SalixStore.Repo.query!("DELETE FROM agent_loops")

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      restore(:salix_store, :s3_backend, prev_store)
      restore(:salix_agent, :loops_max_active_per_agent, prev_agent_max)
      restore(:salix_agent, :llm, prev_llm)
    end)

    ctx = new_agent_ctx!()
    sha = :crypto.hash(:sha256, @elf) |> Base.encode16(case: :lower)

    {:ok,
     agent_id: ctx.agent_id,
     session_id: ctx.session_id,
     sha: sha,
     path: "/loops/main.elf",
     ctx: ctx}
  end

  # A worker Agent with `/loops/main.elf` in its workspace, and the context of
  # a person acting in its Session.
  defp new_agent_ctx! do
    agent_id = SalixAgent.TestSupport.new_agent_id()
    session_id = SalixStore.Ids.new_session_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id, %{"role" => "worker"})
    :ok = put_file!(agent_id, "/loops/main.elf", @elf)

    %{
      agent_id: agent_id,
      session_id: session_id,
      role: "worker",
      acting: {:person, person_origin("u1"), nil}
    }
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp put_file!(agent_id, path, content) do
    {:ok, event} = AgentWorkspace.prepare_write(agent_id, path, content)

    {:ok, _} =
      AgentWorkspace.seed_operation(
        agent_id,
        "loops-test:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [event]
      )

    :ok
  end

  defp create!(ctx, _sha, attrs \\ %{}) do
    {:ok, loop} = Loops.create(ctx, Map.merge(%{"path" => "/loops/main.elf"}, attrs))
    loop
  end

  # A Worker round that a Message of Task `task_id` started, in the Worker's
  # own Session of that Task.
  defp in_task(ctx, task_id) do
    Map.merge(ctx, %{
      session_id: SalixStore.Ids.new_session_id(),
      acting:
        {:person,
         %{
           "provider" => "internal",
           "conversation_kind" => "agent_task",
           "conversation_id" => task_id,
           "agent_group_id" => group_id(ctx)
         }, nil}
    })
  end

  defp group_id(ctx) do
    {:ok, agent} = SalixAgent.Control.get(ctx.agent_id)
    agent["group_id"]
  end

  defp put_probes! do
    previous =
      Map.new(
        [:loop_task_owner_mod, :loop_authorization_adapter],
        &{&1, SystemsRuntime.get_env(:salix_agent, &1)}
      )

    SystemsRuntime.PersistentTerm.put({OwnerProbe, :test}, self())
    SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, OwnerProbe)
    SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, DeliveryProbe)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({OwnerProbe, :test})
      Enum.each(previous, fn {key, value} -> restore(:salix_agent, key, value) end)
    end)
  end

  test "a Worker round that works a Task binds its Loop to that Task, and the Task runs one Loop",
       %{ctx: ctx, sha: sha} do
    task_a = in_task(ctx, "cnv_a")
    a = create!(task_a, sha)
    assert a["task_conversation_id"] == "cnv_a"
    assert {:ok, %{"task_conversation_id" => "cnv_a"} = record} = Store.get(a["loop_id"])
    assert record["session_id"] == task_a.session_id

    a_id = a["loop_id"]

    # Creating again in the Task gives its one Loop a new program.
    assert {:ok, %{"loop_id" => ^a_id}} = Loops.create(task_a, %{"path" => "/loops/main.elf"})

    # A round without a Task Message still works its Task: one the Task's
    # Loop woke, or any round of the Task's Session.
    woken = %{
      task_a
      | session_id: SalixStore.Ids.new_session_id(),
        acting: {:source, SalixAgent.Principal.loop_origin(a_id, "comma_user|u1"), nil}
    }

    assert {:ok, "cnv_a"} = Loops.round_task(woken)
    assert {:ok, "cnv_a"} = Loops.round_task(Map.put(task_a, :acting, :none))

    # Another Task's round binds its own Loop.
    assert create!(in_task(ctx, "cnv_b"), sha)["task_conversation_id"] == "cnv_b"

    # A Router round in the Task and a Worker round outside any Task work no
    # Task: their Loops stay unbound.
    refute Map.has_key?(create!(%{task_a | role: "router"}, sha), "task_conversation_id")
    refute Map.has_key?(create!(ctx, sha), "task_conversation_id")
  end

  test "the Task layer requests one Task's Loop, reads it in one batch, ends and deletes it",
       %{ctx: ctx, sha: sha} do
    group = group_id(ctx)

    request = fn task, trigger ->
      Loops.request_task_loop(%{
        "tenant_id" => "tenant",
        "group_id" => group,
        "agent_id" => ctx.agent_id,
        "task_conversation_id" => task,
        "trigger" => trigger,
        "max_runs" => 3
      })
    end

    assert {:ok, %{"status" => "pending", "loop_id" => a_id, "run_count" => 0}} =
             request.("cnv_a", %{"every_minutes" => 60})

    # A repeated request keeps the pending Loop; the Worker binds its program.
    assert {:ok, %{"loop_id" => ^a_id}} = request.("cnv_a", %{"every_minutes" => 30})

    assert %{"loop_id" => ^a_id, "trigger" => %{"every_minutes" => 60}} =
             create!(in_task(ctx, "cnv_a"), sha)

    assert {:error, {:task_loop_exists, ^a_id}} = request.("cnv_a", %{"every_minutes" => 60})

    incidental = create!(in_task(ctx, "cnv_b"), sha)
    free = create!(ctx, sha)

    assert {:ok,
            %{
              "cnv_a" => %{
                "status" => "active",
                "trigger" => %{"every_minutes" => 60},
                "max_runs" => 3
              },
              "cnv_b" => %{"status" => "active"}
            } = loops} = Loops.task_loops(group, ["cnv_a", "cnv_b", "cnv_none"])

    refute Map.has_key?(loops, "cnv_none")

    # Archive cancels the requested Loop and leaves the others; the Task's end
    # deletes a Loop it did not request.
    assert :ok = Loops.end_task_loops(group, "cnv_a", "archived")
    assert :ok = Loops.end_task_loops(group, "cnv_b", "archived")

    assert {:ok,
            %{"status" => "ended", "ended_reason" => "cancelled", "task_settle_pending" => false}} =
             Store.get(a_id)

    assert {:ok, %{"status" => "active"}} = Store.get(incidental["loop_id"])
    assert :ok = Loops.end_task_loops(group, "cnv_a", "completed")
    assert {:ok, %{"ended_reason" => "cancelled"}} = Store.get(a_id)
    assert :ok = Loops.end_task_loops(group, "cnv_b", "completed")
    assert {:error, :not_found} = Store.get(incidental["loop_id"])

    # An ended Loop gives way to a new request.
    assert {:ok, %{"status" => "pending", "loop_id" => new_id}} =
             request.("cnv_a", %{"events" => "new comments"})

    refute new_id == a_id
    assert {:error, :not_found} = Store.get(a_id)
    assert {:ok, 1} = Loops.delete_task_loops(group, "cnv_a")
    assert {:ok, 0} = Loops.delete_task_loops(group, "cnv_a")
    assert {:ok, _} = Store.get(free["loop_id"])
  end

  # A lifecycle notice wakes the Loop's Session through real delivery, which
  # places the Agent and lets the Reconciler load its Loops. Each test below
  # therefore drives incarnations by hand only before its one such notice.
  test "a Task Loop's wakes reach its Task, count as runs, and its stops reach its Worker there",
       %{ctx: ctx, sha: sha} do
    task = in_task(ctx, "cnv_watch")
    bound = create!(task, sha)
    id = bound["loop_id"]
    {:ok, %{"incarnation" => incarnation}} = Loops.begin_incarnation(id, "node@a", "s1")

    assert {:ok, %{"status" => "skipped"}} = notify(bound, "skip")
    assert {:ok, %{"status" => "active"} = skipped} = Store.get(id)
    assert (skipped["run_count"] || 0) == 0
    refute_received {:loop_woke, _, _}

    assert {:ok, %{"status" => "queued"}} = notify(bound, "comment-1")
    assert_received({:loop_woke, loop, %{"source_id" => source}})

    assert loop == %{
             "group_id" => group_id(ctx),
             "conversation_id" => "cnv_watch",
             "loop_id" => id,
             "agent_id" => ctx.agent_id,
             "session_id" => task.session_id
           }

    assert source == "loop:#{id}:comment-1"
    assert {:ok, %{"run_count" => 1}} = Store.get(id)

    # The same wake again is the same run.
    assert {:ok, %{"status" => "queued"}} = notify(bound, "comment-1")
    assert_received({:loop_woke, _loop, %{"source_id" => ^source}})
    assert {:ok, %{"run_count" => 1}} = Store.get(id)

    assert :ok = Loops.record_exit(id, incarnation, 0)
    settle_receive({:loop_woke, %{"loop_id" => ^id}, %{"source_id" => "loop:" <> _ = exited}})
    assert exited =~ "lifecycle:exited"
    assert {:ok, %{"status" => "paused", "paused_by" => "exited"}} = Store.get(id)
  end

  defmodule CurrentWorker do
    def loop_worker(%{"session_id" => session}), do: {:ok, session}
    def loop_ended(_, _), do: :ok
  end

  describe "Worker Loop context" do
    alias SalixAgent.{ContextProviders, InternalSession}

    setup %{ctx: ctx, sha: sha} do
      task = in_task(ctx, SalixStore.Ids.new_conversation_id())
      %{"loop_id" => id} = create!(task, sha)
      {:ok, row} = Loops.begin_incarnation(id, "node@a", "s1")
      SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, CurrentWorker)
      {:ok, row: row}
    end

    defp source(row, suffix), do: "loop:#{row["id"]}:#{suffix}"

    defp record(row, suffix) do
      :ok = Loops.record_run(row["id"], row["incarnation"], source(row, suffix))
    end

    defp wake(row, suffix, states \\ %{}) do
      source = source(row, suffix)

      origin = %{
        "provider" => "loop",
        "conversation_kind" => "agent_task",
        "agent_group_id" => row["group_id"],
        "conversation_id" => row["task_conversation_id"],
        "loop_id" => row["id"],
        "loop_incarnation" => row["incarnation"],
        "source_message_id" => source
      }

      session =
        InternalSession.new(row["agent_id"], row["session_id"], %{})
        |> InternalSession.apply_event(%{
          "type" => "assistant",
          "message_id" => 1,
          "content" => "done",
          "do_not_send_to_llm" => %{"context_provider_states" => states}
        })
        |> InternalSession.apply_event(%{
          "type" => "delivery",
          "message_id" => 2,
          "from_queue" => true,
          "source_message_id" => source,
          "trusted_origin" => origin,
          "content" => "check"
        })

      {:ok, session} = InternalSession.load(InternalSession.persist(session))
      assert ContextProviders.provider_states(session)["loop_check"] == states["loop_check"]
      {session, [source], [origin]}
    end

    defp check({session, sources, origins}) do
      ContextProviders.with_loop_check(nil, session, "worker", sources, origins)
    end

    test "a new Loop leaves last_review_at_ms unset on prior == 0, reviews on run 2, and stays silent within 24h",
         %{row: row} do
      first = wake(row, 1)
      {:ok, initial} = Store.get(row["id"])
      assert (initial["run_count"] || 0) == 0
      assert is_nil(initial["last_run_source"])
      assert %{messages: [], provider_state: states} = check(first)
      entry0 = get_in(states, ["loop_check", row["id"]])
      assert %{"inc" => 1} = entry0
      assert entry0["last_source"] == source(row, 1)
      refute Map.has_key?(entry0, "last_review_at_ms")
      record(row, 1)
      assert %{messages: [], provider_state: ^states} = check(first)

      t1 = SystemsClock.system_time(:millisecond)
      second = wake(row, 2, states)

      assert %{messages: [%{"runtime_message_type" => "runtime_guidance"}], provider_state: s2} =
               check(second)

      assert %{"inc" => 1, "last_review_at_ms" => ^t1} = get_in(s2, ["loop_check", row["id"]])
      record(row, 2)
      refute check(wake(row, 2, s2))
      assert %{messages: [], provider_state: s3} = check(wake(row, 3, s2))
      assert get_in(s3, ["loop_check", row["id"], "last_source"]) == source(row, 3)
      assert get_in(s3, ["loop_check", row["id"], "last_review_at_ms"]) == t1
    end

    test "an existing Loop gets a 24h periodic review before or after the run commit", %{row: row} do
      for n <- 1..6, do: record(row, n)
      {:ok, previous} = Store.get(row["id"])
      assert previous["run_count"] == 6
      assert previous["last_run_source"] == source(row, 6)

      t0 = SystemsClock.system_time(:millisecond)
      seventh = wake(row, 7)
      delta = check(seventh)

      assert [%{"runtime_message_type" => "runtime_guidance", "content" => content}] =
               delta.messages

      assert content =~ ~r/[A-Za-z]/
      refute content =~ ~r/\p{Han}/u

      assert %{"inc" => 1, "last_review_at_ms" => ^t0} =
               get_in(delta.provider_state, ["loop_check", row["id"]])

      record(row, 7)
      assert check(seventh) == delta
      refute check(wake(row, 7, delta.provider_state))
      refute check(wake(row, 5))
      record(row, 8)
      assert %{messages: [], provider_state: s8} = check(wake(row, 8, delta.provider_state))
      assert get_in(s8, ["loop_check", row["id"], "last_source"]) == source(row, 8)
      assert get_in(s8, ["loop_check", row["id"], "last_review_at_ms"]) == t0

      SystemsClock.advance(24 * 60 * 60 * 1_000 - 1)
      assert %{messages: [], provider_state: s9} = check(wake(row, 9, s8))
      assert get_in(s9, ["loop_check", row["id"], "last_source"]) == source(row, 9)
      assert get_in(s9, ["loop_check", row["id"], "last_review_at_ms"]) == t0

      SystemsClock.advance(1)
      refute check(wake(row, 9, s9))
      record(row, 9)
      t1 = SystemsClock.system_time(:millisecond)

      assert %{messages: [_], provider_state: next_states} = check(wake(row, 10, s9))

      assert get_in(next_states, ["loop_check", row["id"], "last_review_at_ms"]) == t1
    end

    test "only the final recorded source qualifies after the run limit", %{row: row} do
      {:ok, _} = Store.update(row["id"], fn r -> {:ok, Map.put(r, "max_runs", 2)} end)
      record(row, 1)
      record(row, 2)
      assert {:ok, %{"status" => "ended", "ended_reason" => "max_runs"}} = Store.get(row["id"])
      assert %{messages: [_]} = check(wake(row, 2))
      refute check(wake(row, 1))
      refute check(wake(row, 3))
    end

    test "activation keeps interaction tools and private memory with the Loop mark", %{row: row} do
      retained = %{
        "interaction_tools" => %{"tools" => ["reply"]},
        "private_standing_memory" => %{"revision" => 1}
      }

      {session, sources, origins} = wake(row, 1, retained)
      {:delta, base} = ContextProviders.prepare_activation_delta(session, %{role: "worker"})
      delta = ContextProviders.with_loop_check(base, session, "worker", sources, origins)
      assert delta.messages == base.messages
      assert Map.delete(delta.provider_state, "loop_check") == base.provider_state
      expected = Map.put(retained, "loop_check", delta.provider_state["loop_check"])
      {next, _, _} = wake(row, 2, delta.provider_state)
      {:delta, updated} = ContextProviders.prepare_activation_delta(next, %{role: "worker"})
      assert Map.take(updated.provider_state, Map.keys(expected)) == expected
    end

    test "bridges owner Home follow-ups and closed portrait focus while staying backward compatible with legacy loop_check true",
         %{row: row} do
      defmodule LivingLoopPortMock do
        def loop_living_context(_tenant, _group, opts, _budget) do
          case opts[:since_home_seq] do
            nil ->
              {:ok,
               %{
                 focus_lines: ["duty: term:Hanmo Maintains Hanmo iPad app"],
                 focus_fp: "fp_hanmo_v1",
                 home_updates: ["Check why mainland China orders spiked yesterday afternoon"],
                 home_seq: 12
               }}

            12 ->
              {:ok,
               %{
                 focus_lines: ["duty: term:Hanmo Maintains Hanmo iPad app"],
                 focus_fp: "fp_hanmo_v1",
                 home_updates: [],
                 home_seq: 12
               }}
          end
        end
      end

      prev_port = SystemsRuntime.fetch_env(:salix_agent, :standing_memory_port_mod)
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, LivingLoopPortMock)

      on_exit(fn ->
        case prev_port do
          {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, mod)
          :error -> SystemsRuntime.delete_env(:salix_agent, :standing_memory_port_mod)
        end
      end)

      record(row, 1)
      record(row, 2)

      # Legacy `loop_check: %{id => true}` unlocks one review on prior > 0, migrates to
      # `last_review_at_ms`, and bridges Home follow-up and focus delta.
      t0 = SystemsClock.system_time(:millisecond)
      legacy = wake(row, 3, %{"loop_check" => %{row["id"] => true}})
      delta = check(legacy)
      assert [%{"content" => content}] = delta.messages
      assert content =~ "mainland China orders spiked"
      assert content =~ "Maintains Hanmo iPad app"

      assert %{"last_review_at_ms" => ^t0, "home_seq" => 12, "focus_fp" => "fp_hanmo_v1"} =
               get_in(delta.provider_state, ["loop_check", row["id"]])

      # Next wake with unchanged focus and no new Home messages still persists last_source without injecting a message.
      record(row, 3)
      delta_quiet = check(wake(row, 4, delta.provider_state))
      assert %{messages: [], provider_state: next_states} = delta_quiet
      assert get_in(next_states, ["loop_check", row["id"], "last_source"]) == source(row, 4)
      refute check(wake(row, 4, next_states))

      # Repeated silent no_reply runs do NOT self-nudge without a new Home message or focus delta.
      record(row, 4)
      {quiet_sess, quiet_sources, quiet_origins} = wake(row, 5, next_states)

      quiet_msgs =
        for i <- 1..4 do
          %{
            id: i,
            role: "assistant",
            tool_calls: [%{name: "end_turn", args: %{"outcome" => "done", "no_reply" => true}}]
          }
        end

      shifted_existing =
        quiet_sess
        |> InternalSession.get(:messages)
        |> Enum.with_index(5)
        |> Enum.map(fn {m, idx} -> Map.put(m, :id, idx) end)

      quiet_sess =
        InternalSession.open(%{
          InternalSession.export(quiet_sess)
          | messages: quiet_msgs ++ shifted_existing,
            last_ack_message_id: 4,
            next_message_id: 5 + length(shifted_existing)
        })

      delta_still_quiet =
        ContextProviders.with_loop_check(nil, quiet_sess, "worker", quiet_sources, quiet_origins)

      assert %{messages: []} = delta_still_quiet
    end

    test "forwards persisted non-empty loop_name to living context so topic-prioritized long Chinese focus lines remain intact",
         %{row: row} do
      expected_name = "青瓷画板提及监控"

      {:ok, named_row} =
        Store.update(row["id"], fn r -> {:ok, Map.put(r, "name", expected_name)} end)

      assert named_row["name"] == expected_name
      test_pid = self()

      defmodule LivingLoopFocusNamePortMock do
        def loop_living_context(_tenant, _group, opts, _budget) do
          send(Process.get(:living_loop_focus_test_pid), {:living_opts, opts})

          if opts[:loop_name] == "青瓷画板提及监控" do
            {:ok,
             %{
               focus_status: :ok,
               focus_lines: [
                 "ongoing: term:青瓷画板 正在推进青瓷画板的跨端画布移植，已完成安全区适配、笔压采样与离线导出脚本，并进入首轮性能基线回归。"
               ],
               focus_fp: "fp_kestrel_v1",
               home_updates: [],
               home_seq: 18
             }}
          else
            {:ok,
             %{focus_status: :ok, focus_lines: [], focus_fp: nil, home_updates: [], home_seq: 18}}
          end
        end
      end

      Process.put(:living_loop_focus_test_pid, test_pid)
      prev_port = SystemsRuntime.fetch_env(:salix_agent, :standing_memory_port_mod)

      SystemsRuntime.put_env(
        :salix_agent,
        :standing_memory_port_mod,
        LivingLoopFocusNamePortMock
      )

      on_exit(fn ->
        case prev_port do
          {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, mod)
          :error -> SystemsRuntime.delete_env(:salix_agent, :standing_memory_port_mod)
        end
      end)

      record(named_row, 1)
      delta = check(wake(named_row, 2, %{"loop_check" => %{named_row["id"] => true}}))

      assert_received {:living_opts, opts}
      assert opts[:loop_name] == expected_name

      assert [%{"content" => content}] = delta.messages
      assert content =~ "并进入首轮性能基线回归。"

      assert get_in(delta.provider_state, ["loop_check", named_row["id"], "focus_fp"]) ==
               "fp_kestrel_v1"
    end

    test "prior == 0 does not consume focus_fp before it is shown, and empty focus resets fp", %{
      row: row
    } do
      defmodule FocusTogglePortMock do
        def loop_living_context(_tenant, _group, _opts, _budget) do
          case Process.get(:focus_toggle_mode, :hanmo) do
            :hanmo ->
              {:ok,
               %{
                 focus_status: :ok,
                 focus_lines: ["Maintains Hanmo iPad app"],
                 focus_fp: "fp_hanmo_v1",
                 home_updates: [],
                 home_seq: 5
               }}

            :empty ->
              {:ok,
               %{
                 focus_status: :ok,
                 focus_lines: [],
                 focus_fp: nil,
                 home_updates: [],
                 home_seq: 5
               }}
          end
        end
      end

      prev_port = SystemsRuntime.fetch_env(:salix_agent, :standing_memory_port_mod)
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, FocusTogglePortMock)

      on_exit(fn ->
        case prev_port do
          {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, mod)
          :error -> SystemsRuntime.delete_env(:salix_agent, :standing_memory_port_mod)
        end
      end)

      # Run 0 (brand new loop): silent, does NOT consume focus_fp.
      Process.put(:focus_toggle_mode, :hanmo)
      d0 = check(wake(row, 1))
      assert %{messages: [], provider_state: s0} = d0
      assert is_nil(get_in(s0, ["loop_check", row["id"], "focus_fp"]))
      record(row, 1)

      # Run 1 (prior == 1): shows focus_lines and records focus_fp.
      d1 = check(wake(row, 2, s0))
      assert [%{"content" => c1}] = d1.messages
      assert c1 =~ "Maintains Hanmo iPad app"
      assert get_in(d1.provider_state, ["loop_check", row["id"], "focus_fp"]) == "fp_hanmo_v1"
      record(row, 2)

      # Run 2: confirmed empty portrait clears focus_fp.
      Process.put(:focus_toggle_mode, :empty)
      d2 = check(wake(row, 3, d1.provider_state))
      assert %{messages: [], provider_state: s2} = d2
      assert is_nil(get_in(s2, ["loop_check", row["id"], "focus_fp"]))
      record(row, 3)

      # Run 3: restoring the same focus triggers injection again.
      Process.put(:focus_toggle_mode, :hanmo)
      d3 = check(wake(row, 4, s2))
      assert [%{"content" => c3}] = d3.messages
      assert c3 =~ "Maintains Hanmo iPad app"
    end

    test "only a single current Worker wake outside preset and lifecycle events qualifies", %{
      row: row
    } do
      record(row, "first")
      record(row, "second")
      {session, sources, [origin] = origins} = wake(row, "second")
      refute ContextProviders.with_loop_check(nil, session, "router", sources, origins)
      refute ContextProviders.with_loop_check(nil, session, "worker", sources, origins ++ origins)
      refute ContextProviders.with_loop_check(nil, session, "worker", sources ++ sources, origins)

      for change <- [%{"preset_reflection" => true}, %{"conversation_id" => "other"}] do
        refute ContextProviders.with_loop_check(nil, session, "worker", sources, [
                 Map.merge(origin, change)
               ])
      end

      record(row, "lifecycle:paused")
      {notice, ids, refs} = wake(row, "lifecycle:paused")
      refute ContextProviders.with_loop_check(nil, notice, "worker", ids, refs)
      refute ContextProviders.with_loop_check(nil, session, "worker", sources, origins)
      {:ok, _} = Store.update(row["id"], fn r -> {:ok, put_in(r, ["config", "preset"], true)} end)
      {preset, ids, refs} = wake(row, "preset")
      refute ContextProviders.with_loop_check(nil, preset, "worker", ids, refs)
    end

    test "24h periodic review unlocks legacy checked maps, re-anchors unchanged focus_lines, and keeps Home-only updates from resetting the review timer",
         %{row: row} do
      defmodule PeriodicReviewPortMock do
        def loop_living_context(_tenant, _group, opts, _budget) do
          home_updates =
            case Process.get(:periodic_review_home_update) do
              nil -> []
              msg -> [msg]
            end

          next_seq =
            if home_updates == [],
              do: opts[:since_home_seq] || 20,
              else: (opts[:since_home_seq] || 20) + 1

          {:ok,
           %{
             focus_status: :ok,
             focus_lines: [
               "duty: term:KestrelStudio Maintains KestrelStudio vector canvas app"
             ],
             focus_fp: "fp_kestrel_stable",
             home_updates: home_updates,
             home_seq: next_seq
           }}
        end
      end

      prev_port = SystemsRuntime.fetch_env(:salix_agent, :standing_memory_port_mod)
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, PeriodicReviewPortMock)

      on_exit(fn ->
        Process.delete(:periodic_review_home_update)

        case prev_port do
          {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, mod)
          :error -> SystemsRuntime.delete_env(:salix_agent, :standing_memory_port_mod)
        end
      end)

      record(row, 1)
      record(row, 2)

      # Legacy `%{"checked" => true}` row without `last_review_at_ms` unlocks on next effective wake,
      # re-anchors focus_lines even when focus_fp already matches, and migrates to `last_review_at_ms`.
      t0 = SystemsClock.system_time(:millisecond)

      legacy_map_state = %{
        "loop_check" => %{
          row["id"] => %{
            "checked" => true,
            "inc" => 1,
            "last_source" => source(row, 2),
            "focus_fp" => "fp_kestrel_stable",
            "home_seq" => 20
          }
        }
      }

      d1 = check(wake(row, 3, legacy_map_state))
      assert [%{"content" => c1}] = d1.messages
      assert c1 =~ "Maintains KestrelStudio vector canvas app"

      entry1 = get_in(d1.provider_state, ["loop_check", row["id"]])
      assert entry1["last_review_at_ms"] == t0
      assert entry1["focus_fp"] == "fp_kestrel_stable"
      refute Map.has_key?(entry1, "checked")

      # Same-source replay stays deduplicated.
      record(row, 3)
      refute check(wake(row, 3, d1.provider_state))

      # Subsequent wake within 24h without Home or focus changes injects zero messages.
      SystemsClock.advance(6 * 60 * 60 * 1_000)
      d2 = check(wake(row, 4, d1.provider_state))
      assert %{messages: [], provider_state: s2} = d2
      assert get_in(s2, ["loop_check", row["id"], "last_review_at_ms"]) == t0
      record(row, 4)

      # Home-only update at +12h injects the Home lead without refreshing `last_review_at_ms`
      # or redundantly re-attaching unchanged focus_lines.
      SystemsClock.advance(6 * 60 * 60 * 1_000)
      Process.put(:periodic_review_home_update, "Check whether regional pricing update landed")
      d3 = check(wake(row, 5, s2))
      assert [%{"content" => c3}] = d3.messages
      assert c3 =~ "Check whether regional pricing update landed"
      refute c3 =~ "Maintains KestrelStudio vector canvas app"
      assert get_in(d3.provider_state, ["loop_check", row["id"], "last_review_at_ms"]) == t0
      assert get_in(d3.provider_state, ["loop_check", row["id"], "home_seq"]) == 21
      Process.delete(:periodic_review_home_update)
      record(row, 5)

      # Advancing another 12h (24h total since t0) triggers periodic review and re-anchors focus_lines
      # even though focus_fp is unchanged.
      SystemsClock.advance(12 * 60 * 60 * 1_000)
      t24 = SystemsClock.system_time(:millisecond)
      d4 = check(wake(row, 6, d3.provider_state))
      assert [%{"content" => c4}] = d4.messages
      assert c4 =~ "Maintains KestrelStudio vector canvas app"
      assert get_in(d4.provider_state, ["loop_check", row["id"], "last_review_at_ms"]) == t24
      record(row, 6)

      # Next wake shortly after the 24h review is silent again.
      SystemsClock.advance(60 * 60 * 1_000)
      d5 = check(wake(row, 7, d4.provider_state))
      assert %{messages: []} = d5
    end

    test "persists last_source on silent wakes when standing memory returns nil or unavailable so cross-24h replay does not consume the review window",
         %{row: row} do
      defmodule EmptyLivingPortMock do
        def loop_living_context(_tenant, _group, _opts, _budget) do
          Process.get(:empty_living_port_result, {:ok, nil})
        end
      end

      prev_port = SystemsRuntime.fetch_env(:salix_agent, :standing_memory_port_mod)
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, EmptyLivingPortMock)

      on_exit(fn ->
        Process.delete(:empty_living_port_result)

        case prev_port do
          {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, mod)
          :error -> SystemsRuntime.delete_env(:salix_agent, :standing_memory_port_mod)
        end
      end)

      for {port_result, base_idx} <- [{{:ok, nil}, 1}, {:unavailable, 10}] do
        Process.put(:empty_living_port_result, port_result)
        record(row, base_idx)

        # Run 2 (prior > 0): review injects and records last_review_at_ms.
        t0 = SystemsClock.system_time(:millisecond)
        assert %{messages: [_], provider_state: s2} = check(wake(row, base_idx + 1))
        assert get_in(s2, ["loop_check", row["id"], "last_review_at_ms"]) == t0
        record(row, base_idx + 1)

        # At 24h - 1ms: Run 3 is silent (0 messages) and persists last_source without changing last_review_at_ms.
        SystemsClock.advance(24 * 60 * 60 * 1_000 - 1)
        assert %{messages: [], provider_state: s3} = check(wake(row, base_idx + 2, s2))
        assert get_in(s3, ["loop_check", row["id"], "last_source"]) == source(row, base_idx + 2)
        assert get_in(s3, ["loop_check", row["id"], "last_review_at_ms"]) == t0

        # Crossing 24h: replaying the unsettled Run 3 source returns nil (0 injection, review timer untouched).
        SystemsClock.advance(1)
        refute check(wake(row, base_idx + 2, s3))
        record(row, base_idx + 2)

        # Run 4 (new source after 24h): triggers the periodic review and updates last_review_at_ms.
        t24 = SystemsClock.system_time(:millisecond)
        assert %{messages: [_], provider_state: s4} = check(wake(row, base_idx + 3, s3))
        assert get_in(s4, ["loop_check", row["id"], "last_review_at_ms"]) == t24
        assert get_in(s4, ["loop_check", row["id"], "last_source"]) == source(row, base_idx + 3)
        record(row, base_idx + 3)
      end
    end
  end

  describe "a Task's Loop takes a new program" do
    setup %{ctx: ctx} do
      {:ok, %{"loop_id" => id}} =
        Loops.request_task_loop(%{
          "tenant_id" => "tenant",
          "group_id" => group_id(ctx),
          "agent_id" => ctx.agent_id,
          "task_conversation_id" => "cnv_fix",
          "trigger" => %{"every_minutes" => 60},
          "max_runs" => 5
        })

      task = in_task(ctx, "cnv_fix")

      {:ok, %{"loop_id" => ^id}} =
        Loops.create(task, %{
          "path" => "/loops/main.elf",
          "name" => "release check",
          "config" => %{"repo" => "a/b"}
        })

      {:ok, %{"incarnation" => incarnation}} = Loops.begin_incarnation(id, "node@a", "s1")
      :ok = Loops.record_run(id, incarnation, "loop:#{id}:run-1")
      :ok = Loops.put_checkpoint(id, incarnation, %{"cursor" => 3})
      next = <<0x7F, ?E, ?L, ?F, 9, 9>>
      :ok = put_file!(ctx.agent_id, "/loops/next.elf", next)

      {:ok,
       id: id,
       task: in_task(ctx, "cnv_fix"),
       incarnation: incarnation,
       next_sha: :crypto.hash(:sha256, next) |> Base.encode16(case: :lower)}
    end

    test "after it exited, in the same Loop with its trigger, limits and runs", %{
      id: id,
      task: task,
      incarnation: incarnation,
      next_sha: next_sha
    } do
      :ok = Loops.record_exit(id, incarnation, -5, host_error())

      assert {:ok, %{"status" => "paused", "exit_code" => -5, "failure" => "last" <> _}} =
               Store.get(id)

      assert {:ok, replaced} = Loops.create(task, %{"path" => "/loops/next.elf"})
      assert_replaced(replaced, id, incarnation, next_sha)
    end

    test "after it failed, and while it runs, within a full quota", %{
      id: id,
      task: task,
      incarnation: incarnation,
      next_sha: next_sha
    } do
      for _ <- 0..Loops.restart_limit(),
          do: {:ok, _} = Loops.record_failure(id, incarnation, "fault")

      assert {:ok, %{"status" => "failed", "restart_count" => 3}} = Store.get(id)

      assert {:ok, replaced} = Loops.create(task, %{"path" => "/loops/next.elf"})
      assert_replaced(replaced, id, incarnation, next_sha)

      # An active Loop is not counted again against the quota it holds.
      SystemsRuntime.put_env(:salix_agent, :loops_max_active_per_agent, 1)
      assert {:ok, again} = Loops.create(task, %{"path" => "/loops/main.elf"})
      assert again["loop_id"] == id
      assert again["incarnation"] > replaced["incarnation"]
      # Any other Loop still meets the quota.
      assert {:error, {:quota, :agent, 1}} =
               Loops.create(%{task | role: "router"}, %{"path" => "/loops/main.elf"})
    end

    test "but keeps its trigger and does not restart once ended", %{id: id, task: task} do
      assert {:error, {:invalid, "trigger"}} =
               Loops.create(task, %{"path" => "/loops/next.elf", "every_minutes" => 30})

      {:ok, _} = Loops.end_loop(id, "max_runs", false)

      assert {:error, {:not_active, "ended"}} =
               Loops.create(task, %{"path" => "/loops/next.elf"})

      assert {:ok, %{"status" => "ended"}} = Store.get(id)
    end

    test "refuses to replace or device-pause a Loop paused by user or admin until resumed", %{
      id: id,
      task: task,
      ctx: ctx
    } do
      prev_dispatch = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
      SystemsRuntime.put_env(:salix_agent, :env_dispatch, DeviceDispatch)

      on_exit(fn ->
        SystemsRuntime.PersistentTerm.erase({DeviceDispatch, :status})
        restore(:salix_agent, :env_dispatch, prev_dispatch)
      end)

      for actor <- ["user", "admin"] do
        {:ok, _} = Loops.pause(ctx.agent_id, id, actor)

        for status <- ["disconnected", "connected"] do
          SystemsRuntime.PersistentTerm.put({DeviceDispatch, :status}, status)
          assert {:error, :user_paused} = Loops.pause_until_device(ctx.agent_id, id, "dev_mac")
          assert {:ok, %{"status" => "paused", "paused_by" => ^actor}} = Store.get(id)

          assert_raise RuntimeError, ~r/paused by a person/i, fn ->
            SalixAgent.Tools.Loops.pause(%{"loop_id" => id, "until_device_id" => "dev_mac"}, task)
          end
        end

        if actor == "admin",
          do: assert({:ok, %{"paused_by" => "admin"}} = Loops.pause(ctx.agent_id, id, "user"))

        assert {:error, :user_paused} = Loops.create(task, %{"path" => "/loops/next.elf"})

        assert_raise RuntimeError, ~r/paused by a person/i, fn ->
          SalixAgent.Tools.Loops.create(%{"path" => "/loops/next.elf"}, task)
        end

        assert {:ok, %{"status" => "active"}} = Loops.resume(ctx.agent_id, id)
      end
    end
  end

  defp host_error, do: %{"capability" => "agent.notify", "message" => "dedup_key is required"}

  defp assert_replaced(replaced, id, incarnation, next_sha) do
    assert %{
             "loop_id" => ^id,
             "status" => "active",
             "artifact_sha256" => ^next_sha,
             "path" => "/loops/next.elf",
             "trigger" => %{"every_minutes" => 60},
             "max_runs" => 5,
             "run_count" => 1,
             "restart_count" => 0,
             "name" => "release check",
             "config" => %{"repo" => "a/b"}
           } = replaced

    assert replaced["incarnation"] > incarnation
    refute Map.has_key?(replaced, "failure")
    refute Map.has_key?(replaced, "exit_code")
    refute Map.has_key?(replaced, "paused_by")
    assert {:ok, %{"checkpoint" => %{"cursor" => 3}, "object_id" => nil}} = Store.get(id)
  end

  describe "a non-zero exit after a failed host call" do
    setup %{ctx: ctx, sha: sha} do
      loop = create!(in_task(ctx, "cnv_exit"), sha)

      {:ok, %{"incarnation" => incarnation}} =
        Loops.begin_incarnation(loop["loop_id"], "node@a", "s1")

      {:ok, loop: loop, id: loop["loop_id"], incarnation: incarnation}
    end

    test "names the call in the Loop's failure, loop.get and the exit notice", %{
      ctx: ctx,
      loop: loop,
      id: id
    } do
      # The Host answers the guest's failed call and keeps it for the object;
      # the object's exit carries it to the Reconciler.
      state = %Host.State{objects: %{"obj-1" => loop_ref(loop)}}
      token = make_ref()
      job = %SalixAgent.DependencyJob{token: token, kind: :loop_control}

      state = %{
        state
        | host_calls: %{
            token => %{job: job, rpc_id: "r1", object_id: "obj-1", capability: "agent.notify"}
          }
      }

      {:noreply, state} =
        Host.handle_info(
          {:dependency_job_result, token, {:error, "dedup_key is required"}},
          state
        )

      assert state.host_errors["obj-1"] == host_error()

      status =
        Host.terminal_status(
          %{"state" => "exited", "outcome" => %{"exit_code" => -5}},
          state.host_errors["obj-1"]
        )

      assert :ok = Reconciler.object_terminal(loop_ref(loop), "obj-1", status)

      expected = "last failed host call agent.notify: dedup_key is required"
      assert {:ok, %{"exit_code" => -5, "failure" => ^expected}} = Store.get(id)
      assert {:ok, %{"failure" => ^expected}} = Loops.get(ctx.agent_id, id)

      settle_receive({:loop_woke, %{"loop_id" => ^id}, %{"content" => content}})
      assert content =~ "exited with code -5; #{expected}."
    end

    test "without a failed call, or with code 0, records no failure", %{
      id: id,
      incarnation: incarnation
    } do
      :ok = Loops.record_exit(id, incarnation, 0, host_error())
      assert {:ok, %{"exit_code" => 0, "failure" => nil}} = Store.get(id)
      settle_receive({:loop_woke, %{"loop_id" => ^id}, %{"content" => content}})
      refute content =~ "host call"
    end
  end

  test "the Host keeps a Loop object's last failed host call, bounded, and none for a script" do
    loop = %{loop_id: "lop1", incarnation: 1, agent_id: "a", tenant_id: "t"}
    script = %{kind: :script, owner: self(), agent_id: "a"}
    state = %Host.State{objects: %{"loop-obj" => loop, "script-obj" => script}}

    long = String.duplicate("é", 400) <> <<0xFF>>
    state = Host.note_host_error(state, "loop-obj", "web.http_request", long)
    state = Host.note_host_error(state, "script-obj", "agent.notify", "refused")
    state = Host.note_host_error(state, "gone-obj", "agent.notify", "refused")

    assert %{"capability" => "web.http_request", "message" => message} =
             state.host_errors["loop-obj"]

    assert String.valid?(message) and byte_size(message) <= 512
    assert map_keys(state.host_errors) == ["loop-obj"]

    # A deadline is a failed call as well; the later failure is the last one.
    token = make_ref()
    job = %SalixAgent.DependencyJob{token: token, kind: :tool}

    state = %{
      state
      | host_calls: %{
          token => %{job: job, rpc_id: "r2", object_id: "loop-obj", capability: "env.exec"}
        }
    }

    {:noreply, state} = Host.handle_info({:dependency_job_timeout, token}, state)

    assert state.host_errors["loop-obj"] == %{
             "capability" => "env.exec",
             "message" => "capability deadline exceeded"
           }
  end

  defp map_keys(map), do: map |> Map.keys() |> Enum.sort()

  test "a Task Loop that cannot reach its Task pauses as undeliverable", %{ctx: ctx, sha: sha} do
    bound = create!(in_task(ctx, "cnv_watch"), sha)
    id = bound["loop_id"]
    {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
    assert {:error, _} = notify(bound, "gone")

    assert {:ok, %{"status" => "paused", "paused_by" => "undeliverable", "run_count" => 0}} =
             Store.get(id)
  end

  describe "a stranded Loop whose Agent cannot be read" do
    setup do
      prev = SystemsRuntime.get_env(:salix_agent, :loops_agent_missing_grace_ms)
      on_exit(fn -> restore(:salix_agent, :loops_agent_missing_grace_ms, prev) end)
    end

    test "stays active while the Agent is missing for less than the grace", %{ctx: ctx, sha: sha} do
      id = stranded_on_missing_agent!(ctx, sha)

      sweep()
      sweep()

      assert {:ok, %{"status" => "active", "paused_by" => nil}} = Store.get(id)
      refute_received {:loop_woke, %{"loop_id" => ^id}, _source}
    end

    test "pauses as undeliverable past the grace and tells its Task once", %{ctx: ctx, sha: sha} do
      id = stranded_on_missing_agent!(ctx, sha)
      SystemsRuntime.put_env(:salix_agent, :loops_agent_missing_grace_ms, 0)

      sweep()

      assert {:ok, %{"status" => "paused", "paused_by" => "undeliverable"}} = Store.get(id)
      settle_receive({:loop_woke, %{"loop_id" => ^id}, %{"source_id" => "loop:" <> _ = stopped}})
      assert stopped =~ "lifecycle:undeliverable"

      sweep()
      refute_received {:loop_woke, %{"loop_id" => ^id}, _source}
    end

    test "starts the grace again once the Agent is back", %{ctx: ctx, sha: sha} do
      id = stranded_on_missing_agent!(ctx, sha)
      {:ok, %{"agent_id" => missing}} = Store.get(id)

      sweep()
      assert Map.has_key?(missing_agents(), missing)

      SalixAgent.TestSupport.create_control_agent!(missing, %{"role" => "worker"})
      sweep()

      refute Map.has_key?(missing_agents(), missing)
      assert {:ok, %{"status" => "active"}} = Store.get(id)
    end
  end

  test "a Loop whose Group record is gone or unreadable still wakes its Session, and its Agent is started for it",
       %{ctx: ctx, sha: sha} do
    prev_placement = SystemsRuntime.get_env(:salix_agent, :placement)
    SystemsRuntime.PersistentTerm.put({__MODULE__.PlacementProbe, :test}, self())
    SystemsRuntime.PersistentTerm.put({__MODULE__.PlacementProbe, :mode}, :ok)

    on_exit(fn ->
      restore(:salix_agent, :placement, prev_placement)
      SystemsRuntime.PersistentTerm.erase({__MODULE__.PlacementProbe, :test})
      SystemsRuntime.PersistentTerm.erase({__MODULE__.PlacementProbe, :mode})
    end)

    agent_id = ctx.agent_id
    id = create!(ctx, sha)["loop_id"]
    group_key = SalixStore.Keys.ctl_group(SalixStore.Ids.group_id_from_agent!(agent_id))

    for {group, runs} <- [unreadable: 1, missing: 2] do
      case group do
        :unreadable -> Fake.blackhole({:fail, 503, :get, group_key})
        :missing -> :ok = SalixStore.S3.delete(group_key)
      end

      assert {:ok, %{"status" => "queued"}} = notify(%{"loop_id" => id}, "group-#{group}")
      assert {:ok, %{"run_count" => ^runs}} = Store.get(id)

      # Resident on a node that left.
      {:ok, _} = Loops.begin_incarnation(id, "node@gone", "s1")
      SystemsRuntime.put_env(:salix_agent, :placement, __MODULE__.PlacementProbe)
      sweep()
      assert_received {:placement_ensure_started, ^agent_id, [create: false]}
      assert {:ok, %{"status" => "active"}} = Store.get(id)
      restore(:salix_agent, :placement, prev_placement)
      Fake.clear_blackhole()
    end
  end

  defp stranded_on_missing_agent!(ctx, sha) do
    id = create!(in_task(ctx, "cnv_missing_agent"), sha)["loop_id"]
    missing = SalixAgent.TestSupport.new_agent_id()
    {:ok, _} = Store.update(id, fn row -> {:ok, Map.put(row, "agent_id", missing)} end)
    id
  end

  defp sweep do
    SystemsRuntime.Proc.send(SalixAgent.Loops.Reconciler, :sweep)
    :sys.get_state(SalixAgent.Loops.Reconciler)
  end

  defp missing_agents, do: sweep_state().missing_agents
  defp sweep_state, do: :sys.get_state(SalixAgent.Loops.Reconciler)

  defp notify(loop, dedup_key) do
    Capabilities.call(loop_ref(loop), "agent.notify", %{
      "content" => "PR #12 has a new comment",
      "dedup_key" => dedup_key
    })
  end

  test "create records the artifact's path and hash with the creator's authority", %{
    ctx: ctx,
    sha: sha
  } do
    loop =
      create!(ctx, sha, %{
        "name" => "watch",
        "config" => %{"interval_ms" => 500}
      })

    assert loop["status"] == "active"
    assert loop["artifact_sha256"] == sha
    assert loop["path"] == "/loops/main.elf"
    # No per-Loop grant list exists any more: the allowlist is the contract.
    refute Map.has_key?(loop, "capabilities")
    assert loop["incarnation"] == 0

    {:ok, record} = Store.get(loop["loop_id"])
    refute Map.has_key?(record, "elf")
    assert record["elf_path"] == "/loops/main.elf"
    assert {:ok, <<0x7F, ?E, ?L, ?F, 1, 2, 3>>} = Loops.artifact(record)
    assert SalixAgent.Loops.creator(record) == "comma_user|u1"
    assert record["session_id"] == ctx.session_id
  end

  test "live_preset_exists? and live_preset_cadences require a real Task Loop with boolean preset flag",
       %{ctx: ctx, sha: sha} do
    {:ok, agent} = SalixAgent.Control.get(ctx.agent_id)
    tenant_id = agent["tenant_id"]

    # 1. A non-Task agent Loop with config.preset=true must NEVER spoof a built-in preset.
    spoof = create!(ctx, sha, %{"name" => "User spoofed reflection"})
    spoof_id = spoof["loop_id"]

    {:ok, _} =
      Store.update(spoof_id, fn row ->
        {:ok, Map.put(row, "config", %{"preset" => true, "cadence" => "2h"})}
      end)

    refute Store.live_preset_exists?(group_id(ctx), "2h")
    assert {:ok, []} = Store.live_preset_cadences(group_id(ctx), ["2h"])

    # 2. A Task Loop with string "preset" => "true" (not JSONB boolean true) is also ignored.
    str_task_id = "cnv_preset_str_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    str_loop_id = SalixStore.Ids.new_loop_id()

    {:ok, _} =
      Store.create(%{
        "id" => str_loop_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id(ctx),
        "agent_id" => ctx.agent_id,
        "session_id" => ctx.session_id,
        "task_conversation_id" => str_task_id,
        "name" => "String preset",
        "elf_sha256" => sha,
        "elf_path" => "/loops/main.elf",
        "config" => %{"preset" => "true", "cadence" => "2h"},
        "ifc" => %{"creator" => SalixAgent.Principal.encode!(:system)},
        "status" => "active",
        "created_at" => SystemsClock.system_time(:millisecond)
      })

    refute Store.live_preset_exists?(group_id(ctx), "2h")
    assert {:ok, []} = Store.live_preset_cadences(group_id(ctx), ["2h"])

    # 3. A genuine Task Loop with boolean preset=true is recognized and fenced.
    task_id = "cnv_preset_real_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    real_id = SalixStore.Ids.new_loop_id()

    {:ok, _} =
      Store.create(%{
        "id" => real_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id(ctx),
        "agent_id" => ctx.agent_id,
        "session_id" => ctx.session_id,
        "task_conversation_id" => task_id,
        "name" => "Proactive reflection",
        "elf_sha256" => sha,
        "elf_path" => "/loops/main.elf",
        "config" => %{"preset" => true, "cadence" => "2h"},
        "ifc" => %{"creator" => SalixAgent.Principal.encode!(:system)},
        "status" => "active",
        "created_at" => SystemsClock.system_time(:millisecond)
      })

    assert Store.live_preset_exists?(group_id(ctx), "2h")
    refute Store.live_preset_exists?(group_id(ctx), "2h", real_id)
    assert {:ok, ["2h"]} = Store.live_preset_cadences(group_id(ctx), ["2h"])

    {:ok, _} = Loops.end_owned(ctx.agent_id, real_id)
    refute Store.live_preset_exists?(group_id(ctx), "2h")
    assert {:ok, []} = Store.live_preset_cadences(group_id(ctx), ["2h"])
  end

  test "a Loop acts for the person whose message created it", %{ctx: ctx, sha: sha} do
    loop = create!(%{ctx | acting: {:person, person_origin("u2"), nil}}, sha)

    {:ok, record} = Store.get(loop["loop_id"])
    assert SalixAgent.Loops.creator(record) == "comma_user|u2"
  end

  test "a changed or deleted artifact file fails the load, never substitutes", %{
    ctx: ctx,
    sha: sha
  } do
    loop = create!(ctx, sha)
    {:ok, record} = Store.get(loop["loop_id"])

    :ok = put_file!(ctx.agent_id, "/loops/main.elf", <<0x7F, ?E, ?L, ?F, 9, 9, 9>>)
    assert {:error, :artifact_changed} = Loops.artifact(record)

    {:ok, _} =
      AgentWorkspace.seed_operation(ctx.agent_id, "loops-test:delete", %{}, [
        AgentWorkspace.prepare_delete("/loops/main.elf")
      ])

    assert {:error, :artifact_missing} = Loops.artifact(record)
  end

  # A Loop's Worker creates child Tasks in every Group, sandboxes set up or
  # not (a Task inside Salix needs none).
  test "the Loop allowlist names child Task creation, whether or not sandboxes are set up" do
    refute SalixAgent.Sandboxes.enabled?()
    assert "im_api.internal.task.create" in Capabilities.allowed_names()

    assert "im_api.internal.task.create" in Enum.map(
             Capabilities.load_capabilities(),
             & &1["name"]
           )
  end

  test "the allowlist is closed and is what every loop is loaded with", %{ctx: ctx, sha: sha} do
    assert "fs.read_file" in Capabilities.allowed_names()
    refute Enum.any?(Capabilities.allowed_names(), &String.starts_with?(&1, "fs.write"))
    assert Enum.all?(Capabilities.builtin(), &(&1 in Capabilities.allowed_names()))

    # The external environment tools and the HTTP API request are callable;
    # other write tools are not.
    for name <-
          ~w(env.exec env.copy env.process_write env.computer_use device.get web.http_request ssh.open ssh.write ssh.exec ssh.upload ssh.download ssh.close ssh.known_hosts.remove),
        do: assert(name in Capabilities.allowed_names(), "#{name} must be callable")

    for name <-
          ~w(memory.write schedule.create agent.update loop.create script.run im_api.feishu.send_text),
        do: refute(name in Capabilities.allowed_names(), "#{name} must not be callable")

    # spinfoam is handed the whole allowlist, unconstrained, for every object.
    loaded = Capabilities.load_capabilities()
    assert Enum.map(loaded, & &1["name"]) == Capabilities.allowed_names()
    assert Enum.all?(loaded, &(&1["arguments"] == %{}))

    # A call outside the allowlist is refused by Salix before dispatch, whatever
    # the program asks for; there is no grant list on the row to consult.
    loop = create!(ctx, sha)
    ref = loop_ref(loop)

    assert {:error, "capability not available to loops: fs.write_file"} =
             Capabilities.call(ref, "fs.write_file", %{"path" => "/x", "content" => "y"})

    assert {:error, "capability not available to loops: im_api.feishu.send_text"} =
             Capabilities.call(ref, "im_api.feishu.send_text", %{})

    # `capabilities` on create is not an attribute any more; it is ignored, not
    # an error, so an older caller does not fail.
    assert {:ok, ignored} =
             Loops.create(ctx, %{"path" => "/loops/main.elf", "capabilities" => ["fs.write_file"]})

    refute Map.has_key?(ignored, "capabilities")
    refute Map.has_key?(ignored, "read_only")
  end

  test "read_only enforces capability boundary, blocks pinned tools, cannot be downgraded, and fails closed",
       %{ctx: ctx, sha: sha} do
    assert {:error, {:invalid, "read_only"}} =
             Loops.create(ctx, %{"path" => "/loops/main.elf", "read_only" => "yes"})

    put_probes!()
    task = in_task(ctx, "cnv_ro")
    ro = create!(task, sha, %{"read_only" => true})
    assert ro["read_only"] == true
    {:ok, row} = Store.get(ro["loop_id"])
    ref = Reconciler.loop_ref(row)
    assert ref.read_only == true

    prev_adapter = SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter)
    SystemsRuntime.PersistentTerm.put({PinnedAdapter, :test}, self())
    SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, PinnedAdapter)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({PinnedAdapter, :test})
      restore(:salix_agent, :loop_authorization_adapter, prev_adapter)
    end)

    loaded = Enum.map(Capabilities.load_capabilities(row), & &1["name"])
    assert Enum.all?(Capabilities.builtin(), &(&1 in loaded))
    assert "fs.read_file" in loaded
    assert "im_api.internal.read_conversation" in loaded

    for denied <-
          ~w(env.exec device.get ssh.open web.http_request composio.execute decide live_activity.upsert im_api.internal.task.create mcp.custom_read) do
      refute denied in loaded

      assert {:error, "capability not available to loops: " <> ^denied} =
               Capabilities.call(ref, denied, %{})
    end

    refute_received {:pinned_authorize, "mcp.custom_read"}
    assert {:ok, _} = Capabilities.call(ref, "loop.state.get", %{})

    # Replacing a Task Loop cannot downgrade read_only back to false.
    assert {:ok, %{"read_only" => true}} =
             Loops.create(task, %{"path" => "/loops/main.elf", "read_only" => false})

    # Ordinary Loops omit read_only from public/1 and reach PinnedAdapter.authorize/3.
    ordinary = create!(ctx, sha, %{"read_only" => false})
    refute Map.has_key?(ordinary, "read_only")
    {:ok, ord_row} = Store.get(ordinary["loop_id"])
    assert "mcp.custom_read" in Enum.map(Capabilities.load_capabilities(ord_row), & &1["name"])

    refute Capabilities.call(Reconciler.loop_ref(ord_row), "mcp.custom_read", %{}) ==
             {:error, "capability not available to loops: mcp.custom_read"}

    assert_received {:pinned_authorize, "mcp.custom_read"}

    # Missing :read_only fails closed when the store lookup cannot read the row.
    missing_ref = %{Map.delete(ref, :read_only) | loop_id: SalixStore.Ids.new_loop_id()}

    assert {:error, "loop capability check unavailable: :not_found"} =
             Capabilities.call(missing_ref, "env.exec", %{})

    prev_store = SystemsRuntime.get_env(:salix_agent, :loops_store_mod)
    FlakyStore.configure(1)
    SystemsRuntime.put_env(:salix_agent, :loops_store_mod, FlakyStore)
    on_exit(fn -> restore(:salix_agent, :loops_store_mod, prev_store) end)

    assert {:error, "loop capability check unavailable: :unavailable"} =
             Capabilities.call(Map.delete(ref, :read_only), "env.exec", %{})
  end

  test "the per-agent quota is enforced at creation", %{ctx: ctx, sha: sha} do
    SystemsRuntime.put_env(:salix_agent, :loops_max_active_per_agent, 2)
    create!(ctx, sha)
    create!(ctx, sha)
    assert {:error, {:quota, :agent, 2}} = Loops.create(ctx, %{"path" => "/loops/main.elf"})
    {:ok, [a, _b]} = Loops.list(ctx.agent_id)
    assert {:ok, _} = Loops.pause(ctx.agent_id, a["loop_id"])
    assert {:ok, _} = Loops.create(ctx, %{"path" => "/loops/main.elf"})
  end

  describe "a pause until a device connects" do
    setup do
      previous = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
      SystemsRuntime.put_env(:salix_agent, :env_dispatch, DeviceDispatch)
      SystemsRuntime.PersistentTerm.put({DeviceDispatch, :status}, "disconnected")

      on_exit(fn -> restore(:salix_agent, :env_dispatch, previous) end)
    end

    test "the device connecting resumes the Loop", %{ctx: ctx, sha: sha} do
      id = create!(ctx, sha)["loop_id"]
      other = create!(ctx, sha)["loop_id"]
      assert {:ok, _} = Loops.pause(ctx.agent_id, other)

      assert {:ok, %{"status" => "paused"}} =
               Loops.pause_until_device(ctx.agent_id, id, "dev_mac")

      assert {:ok, %{"group_id" => group_id, "paused_by" => "device:dev_mac"}} = Store.get(id)

      assert :ok = Loops.device_connected(%{"group_id" => group_id, "device_id" => "dev_other"})
      assert {:ok, %{"status" => "paused"}} = Store.get(id)

      assert :ok = Loops.device_connected(%{"group_id" => group_id, "device_id" => "dev_mac"})
      assert {:ok, %{"status" => "active", "paused_by" => nil}} = Store.get(id)
      assert {:ok, %{"status" => "paused", "paused_by" => "user"}} = Store.get(other)
    end

    test "a device already back does not leave the Loop waiting", %{ctx: ctx, sha: sha} do
      id = create!(ctx, sha)["loop_id"]
      SystemsRuntime.PersistentTerm.put({DeviceDispatch, :status}, "connected")

      assert {:ok, %{"status" => "active"}} =
               Loops.pause_until_device(ctx.agent_id, id, "dev_mac")
    end

    test "a pause the device's return already ended still succeeds", %{ctx: ctx, sha: sha} do
      SystemsRuntime.put_env(:salix_agent, :loops_max_active_per_agent, 1)
      id = create!(ctx, sha)["loop_id"]
      assert {:ok, %{"group_id" => group_id}} = Store.get(id)
      test = SystemsRuntime.Proc.self()

      SystemsRuntime.PersistentTerm.put({DeviceDispatch, :status}, fn ->
        with {:ok, %{"status" => "paused"}} <- Store.get(id) do
          Loops.device_connected(%{"group_id" => group_id, "device_id" => "dev_mac"})
          SystemsRuntime.Proc.send(test, :reconnected)
        end

        "connected"
      end)

      assert {:ok, %{"status" => "active"}} =
               Loops.pause_until_device(ctx.agent_id, id, "dev_mac")

      assert_received :reconnected
      assert {:ok, %{"status" => "active", "paused_by" => nil}} = Store.get(id)
    end

    test "an earlier refused Loop does not hide a later one", %{ctx: ctx, sha: sha} do
      SystemsRuntime.put_env(:salix_agent, :loops_max_active_per_agent, 1)
      SystemsRuntime.put_env(:salix_agent, :loops_device_wait_page, 1)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_agent, :loops_device_wait_page) end)
      first = create!(ctx, sha)["loop_id"]
      assert {:ok, _} = Loops.pause_until_device(ctx.agent_id, first, "dev_mac")

      other = SalixStore.Ids.new_agent_id(SalixStore.Ids.group_id_from_agent!(ctx.agent_id))
      SalixAgent.TestSupport.create_control_agent!(other, %{"role" => "worker"})
      :ok = put_file!(other, "/loops/main.elf", <<0x7F, ?E, ?L, ?F, 1, 2, 3>>)
      second = create!(%{ctx | agent_id: other}, sha)["loop_id"]
      assert {:ok, _} = Loops.pause_until_device(other, second, "dev_mac")

      assert {:ok, _} = Loops.create(ctx, %{"path" => "/loops/main.elf"})
      assert {:ok, %{"group_id" => group_id}} = Store.get(first)

      assert :ok = Loops.device_connected(%{"group_id" => group_id, "device_id" => "dev_mac"})
      assert {:ok, %{"paused_by" => "quota"}} = Store.get(first)
      assert {:ok, %{"status" => "active"}} = Store.get(second)
    end

    test "an unknown device is refused and the Loop keeps running", %{ctx: ctx, sha: sha} do
      id = create!(ctx, sha)["loop_id"]
      assert {:error, :not_found} = Loops.pause_until_device(ctx.agent_id, id, "dev_gone")
      assert {:ok, %{"status" => "active"}} = Store.get(id)
    end

    test "the quota keeps a Loop paused when its device returns", %{ctx: ctx, sha: sha} do
      SystemsRuntime.put_env(:salix_agent, :loops_max_active_per_agent, 1)
      id = create!(ctx, sha)["loop_id"]
      assert {:ok, _} = Loops.pause_until_device(ctx.agent_id, id, "dev_mac")
      assert {:ok, _} = Loops.create(ctx, %{"path" => "/loops/main.elf"})
      assert {:ok, %{"group_id" => group_id}} = Store.get(id)

      assert :ok = Loops.device_connected(%{"group_id" => group_id, "device_id" => "dev_mac"})
      assert {:ok, %{"status" => "paused", "paused_by" => "quota"}} = Store.get(id)
    end
  end

  test "incarnations fence checkpoints and object attachment", %{ctx: ctx, sha: sha} do
    loop = create!(ctx, sha)
    id = loop["loop_id"]

    assert {:ok, %{"incarnation" => 1, "object_id" => nil}} =
             Loops.begin_incarnation(id, "node@a", "s1")

    assert :ok = Loops.attach_object(id, 1, "o1")
    assert {:error, :stale_incarnation} = Loops.attach_object(id, 0, "o0")
    assert :ok = Loops.put_checkpoint(id, 1, %{"counter" => 1})
    assert {:error, :stale_incarnation} = Loops.put_checkpoint(id, 0, %{"counter" => 9})
    assert {:ok, %{"counter" => 1}} = Loops.get_checkpoint(id)
    # A checkpoint is any JSON value, a bare number included.
    assert :ok = Loops.put_checkpoint(id, 1, 1_794_556_770_000)
    assert {:ok, 1_794_556_770_000} = Loops.get_checkpoint(id)
    assert Loops.current_incarnation?(id, 1)
    refute Loops.current_incarnation?(id, 0)
    assert :ok = Loops.end_incarnation(id, 1)
    assert {:ok, %{"object_id" => nil}} = Store.get(id)
    too_big = %{"blob" => String.duplicate("y", Loops.max_checkpoint_bytes())}
    assert {:error, :checkpoint_too_large} = Loops.put_checkpoint(id, 1, too_big)
    assert {:ok, _} = Loops.pause(ctx.agent_id, id)
    assert {:error, :not_active} = Loops.begin_incarnation(id, "node@a", "s1")
  end

  test "the notification budget rate-limits and then pauses a chatty loop", %{ctx: ctx, sha: sha} do
    loop = create!(ctx, sha)
    id = loop["loop_id"]
    {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")

    for _ <- 1..Loops.notify_window_limit(), do: assert(:ok = Loops.admit_notification(id, 1))
    assert {:error, :rate_limited} = Loops.admit_notification(id, 1)
    assert {:error, :stale_incarnation} = Loops.admit_notification(id, 2)

    # An hour of continuous limiting: age the limited-since stamp.
    {:ok, _} =
      Store.update(id, fn r ->
        {:ok,
         Map.put(r, "notify_limited_since_ms", r["notify_limited_since_ms"] - :timer.hours(2))}
      end)

    assert {:error, :budget_paused} = Loops.admit_notification(id, 1)
    assert {:ok, %{"status" => "paused", "paused_by" => "budget"}} = Store.get(id)
    assert {:error, :not_active} = Loops.admit_notification(id, 1)
  end

  test "a loop that exhausts every notification window for an hour is paused", %{
    ctx: ctx,
    sha: sha
  } do
    id = create!(ctx, sha)["loop_id"]
    {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
    limit = Loops.notify_window_limit()
    windows = div(:timer.hours(1), Loops.notify_window_ms())

    for _ <- 1..limit, do: assert(:ok = Loops.admit_notification(id, 1))
    assert {:error, :rate_limited} = Loops.admit_notification(id, 1)

    # Each window opens with a full budget again, but the limiting began an
    # hour ago and never stopped: a window that ran out carries it over.
    for window <- 1..windows do
      {:ok, _} =
        Store.update(id, fn r ->
          {:ok,
           Map.merge(r, %{
             "notify_window_start_ms" => r["notify_window_start_ms"] - Loops.notify_window_ms(),
             "notify_limited_since_ms" => r["notify_limited_since_ms"] - Loops.notify_window_ms()
           })}
        end)

      for _ <- 1..limit, do: assert(:ok = Loops.admit_notification(id, 1))

      expected = if window == windows, do: :budget_paused, else: :rate_limited
      assert {:error, ^expected} = Loops.admit_notification(id, 1)
    end

    assert {:ok, %{"status" => "paused", "paused_by" => "budget"}} = Store.get(id)
  end

  test "exit pauses the loop once per incarnation", %{ctx: ctx, sha: sha} do
    loop = create!(ctx, sha)
    id = loop["loop_id"]
    {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
    assert :ok = Loops.record_exit(id, 1, 7)

    assert {:ok, %{"status" => "paused", "paused_by" => "exited", "exit_code" => 7}} =
             Store.get(id)

    # Stop any Server started by the exit lifecycle notice so adopt/1 does not race resume/2.
    SalixAgent.TestSupport.stop_all_agents()
    assert {:ok, %{"status" => "active", "incarnation" => 2}} = Loops.resume(ctx.agent_id, id)
    # A late exit notice from the retired incarnation changes nothing.
    assert :ok = Loops.record_exit(id, 1, 9)
    assert {:ok, %{"status" => "active", "exit_code" => 7}} = Store.get(id)
    assert {:error, :already_active} = Loops.resume(ctx.agent_id, id)
  end

  test "archive pauses every active loop and unarchive resumes exactly those", %{
    ctx: ctx,
    sha: sha
  } do
    a = create!(ctx, sha)
    b = create!(ctx, sha)
    {:ok, _} = Loops.pause(ctx.agent_id, b["loop_id"])

    assert {:ok, 1} = Loops.pause_for_archive(ctx.agent_id)
    assert {:ok, %{"status" => "paused", "paused_by" => "archive"}} = Store.get(a["loop_id"])
    assert {:ok, %{"paused_by" => "user"}} = Store.get(b["loop_id"])
    assert {:error, :agent_archived} = Loops.resume(ctx.agent_id, a["loop_id"])

    assert {:ok, 1} = Loops.resume_for_unarchive(ctx.agent_id)
    assert {:ok, %{"status" => "active", "paused_by" => nil}} = Store.get(a["loop_id"])
    assert {:ok, %{"status" => "paused", "paused_by" => "user"}} = Store.get(b["loop_id"])
  end

  test "archiving the agent through control pauses its loops", %{ctx: ctx, sha: sha} do
    loop = create!(ctx, sha)
    {:ok, agent} = SalixAgent.Control.get(ctx.agent_id)
    assert {:ok, _} = SalixAgent.Control.delete(ctx.agent_id, agent["tenant_id"])
    assert {:ok, %{"status" => "paused", "paused_by" => "archive"}} = Store.get(loop["loop_id"])
    assert {:ok, _} = SalixAgent.Control.unarchive(ctx.agent_id, agent["tenant_id"])
    assert {:ok, %{"status" => "active"}} = Store.get(loop["loop_id"])
  end

  test "the loop origin seals the creator's authority under the delegated wrapper" do
    origin = SalixAgent.Principal.loop_origin("lop1_1", "comma_user|u1")
    assert origin["provider"] == "loop"
    assert origin["loop_id"] == "lop1_1"
    assert origin["authority"]["principal"] == "schedule|loop:lop1_1|comma_user|u1"

    assert {:schedule, "loop:lop1_1", {:comma_user, "u1"}} =
             SalixAgent.Principal.from_origin(origin)

    assert SalixAgent.Principal.loop_origin("lop1_1", nil) == nil
  end

  test "a capability call from a stale incarnation is refused at dispatch", %{ctx: ctx, sha: sha} do
    loop = create!(ctx, sha)
    loop_id = loop["loop_id"]
    {:ok, first} = Loops.begin_incarnation(loop_id, "node-a", "session-a")
    stale = %{loop_ref(loop) | incarnation: first["incarnation"]}

    {:ok, second} = Loops.begin_incarnation(loop_id, "node-b", "session-b")
    :ok = Loops.put_checkpoint(loop_id, second["incarnation"], %{"counter" => 2})
    current = %{stale | incarnation: second["incarnation"]}
    refute Loops.current_incarnation?(loop_id, stale.incarnation)

    assert {:error, message} = Capabilities.call(stale, "loop.state.get", %{})
    assert message =~ "no longer current"
    assert {:error, _} = Capabilities.call(stale, "loop.log", %{"message" => "stale"})

    assert {:ok, %{"state" => %{"counter" => 2}}} =
             Capabilities.call(current, "loop.state.get", %{})

    # a paused Loop's resident object is refused too
    assert {:ok, _} = Loops.pause(ctx.agent_id, loop_id)
    assert {:error, _} = Capabilities.call(current, "loop.state.get", %{})
  end

  defmodule PlacementProbe do
    @behaviour SalixAgent.Placement

    @impl true
    def ensure_started(agent_id, opts) do
      test_pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test})
      mode = SystemsRuntime.PersistentTerm.get({__MODULE__, :mode}, :ok)
      SystemsRuntime.Proc.send(test_pid, {:placement_ensure_started, agent_id, opts})

      case mode do
        :raise ->
          raise "simulated placement failure"

        {:deliver_once, secret, event} ->
          SystemsRuntime.PersistentTerm.put({__MODULE__, :mode}, :ok)
          _ = SalixAgent.Loops.deliver_webhook_event(secret, event)
          {:ok, test_pid}

        :ok ->
          {:ok, test_pid}
      end
    end

    @impl true
    def stop_existing(_agent_id, _opts), do: :ok

    @impl true
    def run_on_owner(agent_id, mfa, timeout) do
      test_pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test})
      SystemsRuntime.Proc.send(test_pid, {:placement_run_on_owner, agent_id, mfa, timeout})
      :ok
    end
  end

  test "deliver_to_owner wakes remote, pending-duplicate, stale-cell, and local owners accurately",
       %{
         ctx: ctx,
         sha: sha
       } do
    prev_placement = SystemsRuntime.get_env(:salix_agent, :placement)
    SystemsRuntime.PersistentTerm.put({PlacementProbe, :test}, SystemsRuntime.Proc.self())
    SystemsRuntime.PersistentTerm.put({PlacementProbe, :mode}, :ok)
    SystemsRuntime.put_env(:salix_agent, :placement, PlacementProbe)

    on_exit(fn ->
      restore(:salix_agent, :placement, prev_placement)
      SystemsRuntime.PersistentTerm.erase({PlacementProbe, :test})
      SystemsRuntime.PersistentTerm.erase({PlacementProbe, :mode})
    end)

    loop = create!(ctx, sha)
    id = loop["loop_id"]
    agent_id = ctx.agent_id

    assert SalixAgent.OwnershipCell.fetch(agent_id) == :absent

    {:ok, _} = Loops.configure_webhook(agent_id, id, "enable")
    {:ok, row} = Store.get(id)
    secret = row["webhook_secret"]

    # 1. Placement failure on first delivery never fails admission; duplicate retry
    # while still pending re-triggers the remote wake once placement recovers.
    SystemsRuntime.PersistentTerm.put({PlacementProbe, :mode}, :raise)

    assert {:ok, %{"accepted" => true, "duplicate" => false, "pending" => true}} =
             Loops.deliver_webhook_event(secret, %{
               "event_id" => "wake-1",
               "topic" => "webhook",
               "payload" => %{"action" => "opened"}
             })

    settle()
    assert_received {:placement_ensure_started, ^agent_id, [create: false]}
    refute_received {:placement_run_on_owner, _, _, _}

    SystemsRuntime.PersistentTerm.put({PlacementProbe, :mode}, :ok)

    assert {:ok, %{"accepted" => true, "duplicate" => true, "pending" => true}} =
             Loops.deliver_webhook_event(secret, %{
               "event_id" => "wake-1",
               "topic" => "webhook",
               "payload" => %{"action" => "opened"}
             })

    settle()
    assert_received {:placement_ensure_started, ^agent_id, [create: false]}
    assert_received {:placement_run_on_owner, ^agent_id, {Reconciler, :adopt, [^agent_id]}, 5_000}

    # 2. Once ACKed, duplicate delivery must not trigger another remote wake.
    {:ok, inc} = Loops.begin_incarnation(id, "node@a", "s1")
    assert :ok = Loops.ack_event(id, inc["incarnation"], "wake-1")

    assert {:ok, %{"accepted" => true, "duplicate" => true, "pending" => false}} =
             Loops.deliver_webhook_event(secret, %{
               "event_id" => "wake-1",
               "topic" => "webhook",
               "payload" => %{"action" => "opened"}
             })

    settle()
    refute_received {:placement_ensure_started, _, _}
    refute_received {:placement_run_on_owner, _, _, _}

    # 3. Stale OwnershipCell without a live local Server still uses placement wake.
    SalixAgent.OwnershipCell.install(agent_id, 1)

    on_exit(fn ->
      SalixAgent.OwnershipCell.clear(agent_id)
    end)

    assert {:ok, %{"accepted" => true}} =
             Loops.deliver_webhook_event(secret, %{
               "event_id" => "wake-stale-cell",
               "topic" => "webhook",
               "payload" => %{"action" => "synchronize"}
             })

    settle()
    assert_received {:placement_ensure_started, ^agent_id, [create: false]}
    assert_received {:placement_run_on_owner, ^agent_id, {Reconciler, :adopt, [^agent_id]}, 5_000}

    # 4. In-flight coalescing via OwnerWakeRegistry sends `:again` so an event
    # admitted mid-wake automatically triggers a bounded follow-up adopt pass.
    SystemsRuntime.PersistentTerm.put(
      {PlacementProbe, :mode},
      {:deliver_once, secret,
       %{
         "event_id" => "wake-coalesced-2",
         "topic" => "webhook",
         "payload" => %{"action" => "edited"}
       }}
    )

    assert {:ok, %{"accepted" => true}} =
             Loops.deliver_webhook_event(secret, %{
               "event_id" => "wake-coalesced-1",
               "topic" => "webhook",
               "payload" => %{"action" => "edited"}
             })

    settle()

    # Initial wake + automatic `:again` rerun both invoke ensure_started + run_on_owner.
    assert_received {:placement_ensure_started, ^agent_id, [create: false]}
    assert_received {:placement_run_on_owner, ^agent_id, {Reconciler, :adopt, [^agent_id]}, 5_000}
    assert_received {:placement_ensure_started, ^agent_id, [create: false]}
    assert_received {:placement_run_on_owner, ^agent_id, {Reconciler, :adopt, [^agent_id]}, 5_000}
    refute_received {:placement_ensure_started, _, _}

    # 5. Local owner path: live Server in Registry + OwnershipCell skips Placement.
    {:ok, _} = SystemsRuntime.Registry.register(SalixAgent.Registry, agent_id, :test_server)

    assert {:ok, %{"accepted" => true}} =
             Loops.deliver_webhook_event(secret, %{
               "event_id" => "wake-local",
               "topic" => "webhook",
               "payload" => %{"action" => "reopened"}
             })

    settle()
    refute_received {:placement_ensure_started, _, _}
    refute_received {:placement_run_on_owner, _, _, _}
    :ok = SystemsRuntime.Registry.unregister(SalixAgent.Registry, agent_id)
  end

  test "non-webhook loop.send preserves main 16 KiB payload ceiling even when full envelope exceeds 16 KiB",
       %{ctx: ctx, sha: sha} do
    loop = create!(ctx, sha)
    id = loop["loop_id"]
    long_id = String.duplicate("i", 120)
    long_topic = String.duplicate("t", 120)
    near_16k_payload = %{"blob" => String.duplicate("a", 16_300)}

    assert byte_size(Jason.encode!(near_16k_payload)) <= 16 * 1024

    assert byte_size(
             Jason.encode!(%{
               "event_id" => long_id,
               "topic" => long_topic,
               "payload" => near_16k_payload
             })
           ) > 16 * 1024

    assert {:ok, %{"accepted" => true}} =
             Loops.send_event(ctx.agent_id, id, %{
               "event_id" => long_id,
               "topic" => long_topic,
               "payload" => near_16k_payload
             })

    assert {:error, {:invalid_event, "payload_too_large"}} =
             Loops.send_event(ctx.agent_id, id, %{
               "event_id" => "over-16k",
               "topic" => "t",
               "payload" => %{"blob" => String.duplicate("a", 16_384)}
             })
  end

  defmodule ReadSeam do
    @moduledoc """
    The IM provider seam with the production Feishu, Lark and internal
    manuals. Its agent-aware manual keeps the reads a Worker holds, less the
    operations a test withholds (a revoked role, scope or plugin). Each call
    is reported to the test and answered with the reply the test set.
    """
    @behaviour SalixAgent.Tools.ImRouter

    @connects [
      %{"connect_id" => "internal", "provider" => "internal"},
      %{"connect_id" => "fs1", "provider" => "feishu"},
      %{"connect_id" => "lk1", "provider" => "lark"},
      %{"connect_id" => "sl1", "provider" => "slack"}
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
      withheld = SystemsRuntime.PersistentTerm.get({__MODULE__, :withheld}, [])

      with {:ok, manual} <- provider_manual(provider) do
        {:ok,
         Map.update!(manual, "apis", fn apis ->
           Enum.filter(apis, &(&1["safety"] == "read" and &1["name"] not in withheld))
         end)}
      end
    end

    @impl true
    def call_api(agent_id, provider, api, args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :test}),
        {:provider_call, agent_id, provider, api, args}
      )

      # The operation is revoked while its request is out.
      if SystemsRuntime.PersistentTerm.get({__MODULE__, :revoke_in_flight}, false),
        do: SystemsRuntime.PersistentTerm.put({__MODULE__, :withheld}, [api])

      {:ok, SystemsRuntime.PersistentTerm.get({__MODULE__, :reply})}
    end
  end

  describe "provider message reads" do
    setup do
      previous = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, ReadSeam)
      SystemsRuntime.PersistentTerm.put({ReadSeam, :test}, SystemsRuntime.Proc.self())

      SystemsRuntime.PersistentTerm.put({ReadSeam, :reply}, %{
        "messages" => [],
        "has_more" => false
      })

      on_exit(fn ->
        restore(:salix_agent, :im_provider_mod, previous)

        Enum.each(
          [:test, :reply, :withheld, :revoke_in_flight],
          &SystemsRuntime.PersistentTerm.erase({ReadSeam, &1})
        )
      end)
    end

    test "a Loop calls the Feishu and Lark message reads marked loop_read, and no other provider operation",
         %{ctx: ctx, sha: sha} do
      names = Capabilities.allowed_names()

      for provider <- ~w(feishu lark),
          api <- ~w(get_thread_replies get_chat_history get_message search_messages),
          do: assert("im_api.#{provider}.#{api}" in names)

      # A file download stages bytes in the workspace, a document or sheet
      # read is no message read, and a send writes: none of them is marked.
      for name <-
            ~w(im_api.lark.fetch_message_resource im_api.feishu.fetch_message_resource im_api.feishu.fetch_doc im_api.lark.get_sheet_range im_api.lark.list_chat_files im_api.feishu.send_message im_api.lark.send_message),
          do: refute(name in names, "#{name} must not be callable")

      ref = create!(ctx, sha) |> loop_ref()

      assert {:error, "capability not available to loops: im_api.lark.fetch_message_resource"} =
               Capabilities.call(ref, "im_api.lark.fetch_message_resource", %{
                 "connect_id" => "lk1",
                 "resource_ref" => "lr1.x"
               })

      refute_received {:provider_call, _, _, _, _}

      for {provider, connect} <- [{"lark", "lk1"}, {"feishu", "fs1"}] do
        assert {:ok, %{"tool" => tool, "error" => false, "content" => content}} =
                 Capabilities.call(ref, "im_api.#{provider}.get_thread_replies", %{
                   "connect_id" => connect,
                   "thread_id" => "omt_1",
                   "compact" => true
                 })

        assert tool == "im_api.#{provider}.get_thread_replies"
        assert Jason.decode!(content) == %{"messages" => [], "has_more" => false}
        api = "#{provider}.get_thread_replies"

        assert_received {:provider_call, agent_id, ^provider, ^api, args}
        assert agent_id == ctx.agent_id
        assert args["connect_id"] == connect
        assert args["params"] == %{"thread_id" => "omt_1", "compact" => true}
        # The read acts for the person who created the Loop, so an `account`
        # it names must be theirs.
        assert args["tool_context"]["acting"]["origin"] ==
                 SalixAgent.Principal.loop_origin(ref.loop_id, ref.creator)
      end
    end

    test "a Loop calls the Slack channel history and thread reads, and no other Slack operation",
         %{ctx: ctx, sha: sha} do
      names = Capabilities.allowed_names()
      assert "im_api.slack.get_channel_history" in names
      assert "im_api.slack.get_thread_replies" in names

      for name <-
            ~w(im_api.slack.search im_api.slack.fetch_file im_api.slack.list_channels im_api.slack.post_channel_message im_api.slack.reply_message),
          do: refute(name in names, "#{name} must not be callable")

      loop = create!(ctx, sha)
      {:ok, _} = Loops.begin_incarnation(loop["loop_id"], "node@a", "s1")
      ref = loop_ref(loop)

      for name <- ~w(im_api.slack.search im_api.slack.fetch_file) do
        assert {:error, "capability not available to loops: " <> ^name} =
                 Capabilities.call(ref, name, %{"connect_id" => "sl1", "query" => "x"})
      end

      refute_received {:provider_call, _, _, _, _}

      for {api, params} <- [
            {"get_channel_history", %{"channel" => "C1", "compact" => true}},
            {"get_thread_replies", %{"channel" => "C1", "ts" => "1.000100", "compact" => true}}
          ] do
        assert {:ok, %{"error" => false, "content" => content}} =
                 Capabilities.call(
                   ref,
                   "im_api.slack.#{api}",
                   Map.put(params, "connect_id", "sl1")
                 )

        assert Jason.decode!(content) == %{"messages" => [], "has_more" => false}
        expected_api = "slack." <> api
        assert_received {:provider_call, _, "slack", ^expected_api, args}
        assert args["params"] == params

        # The provider learns the call is a Loop's, and acts for its creator.
        assert args["tool_context"]["loop_id"] == ref.loop_id

        assert args["tool_context"]["acting"]["origin"] ==
                 SalixAgent.Principal.loop_origin(ref.loop_id, ref.creator)
      end
    end

    test "a Slack read of a Loop without a creator acts for nobody and still names its Loop",
         %{ctx: ctx, sha: sha} do
      ref = create!(ctx, sha) |> loop_ref() |> Map.put(:creator, nil)

      assert {:ok, %{"error" => false}} =
               Capabilities.call(ref, "im_api.slack.get_channel_history", %{
                 "connect_id" => "sl1",
                 "channel" => "C1"
               })

      assert_received {:provider_call, _, "slack", "slack.get_channel_history", args}
      assert args["tool_context"]["loop_id"] == ref.loop_id
      assert args["tool_context"]["acting"] == %{"kind" => "none"}
    end

    test "a Slack read draws on the Loop's im_api read budget", %{ctx: ctx, sha: sha} do
      loop = create!(ctx, sha)
      {:ok, _} = Loops.begin_incarnation(loop["loop_id"], "node@a", "s1")
      ref = loop_ref(loop)
      exhaust_im_reads!(loop["loop_id"], 1)

      assert {:error, "rate_limited"} =
               Capabilities.call(ref, "im_api.slack.get_channel_history", %{
                 "connect_id" => "sl1",
                 "channel" => "C1"
               })

      refute_received {:provider_call, _, _, _, _}
    end

    test "a Slack read revoked while its request is out returns nothing to the guest",
         %{ctx: ctx, sha: sha} do
      ref = create!(ctx, sha) |> loop_ref()

      SystemsRuntime.PersistentTerm.put({ReadSeam, :reply}, %{
        "messages" => [%{"ts" => "1.000100", "text" => "secret"}]
      })

      SystemsRuntime.PersistentTerm.put({ReadSeam, :revoke_in_flight}, true)

      assert {:error, "tool not available to this loop: im_api.slack.get_channel_history"} =
               Capabilities.call(ref, "im_api.slack.get_channel_history", %{
                 "connect_id" => "sl1",
                 "channel" => "C1"
               })

      assert_received {:provider_call, _, "slack", "slack.get_channel_history", _}
    end

    # `Loops.Host` runs a tool capability inside a `:tool` dependency job that
    # holds one of the Tenant's slots. The tool must run under that slot: at
    # a per-Tenant limit of one it would otherwise wait on itself until the
    # host call's deadline.
    test "a Loop's tool call runs under the host call's own Tenant slot", %{ctx: ctx, sha: sha} do
      previous = SystemsRuntime.get_env(:salix_agent, :dependency_max_children_per_tenant)
      SystemsRuntime.put_env(:salix_agent, :dependency_max_children_per_tenant, 1)
      on_exit(fn -> restore(:salix_agent, :dependency_max_children_per_tenant, previous) end)

      ref = create!(ctx, sha) |> loop_ref()
      args = %{"connect_id" => "lk1", "message_id" => "om_1"}

      {:ok, job} =
        SalixAgent.DependencyJob.start(
          :tool,
          ref.tenant_id,
          fn -> Capabilities.call(ref, "im_api.lark.get_message", args) end,
          timeout_ms: 5_000
        )

      settle_receive({:dependency_job_result, token, result})
      assert token == job.token
      assert {:ok, %{"error" => false}} = result
      :ok = SalixAgent.DependencyJob.complete(job)
      assert_received {:provider_call, _, "lark", "lark.get_message", _}
    end

    test "a read the Agent's manual no longer lists is refused before it reaches the provider",
         %{ctx: ctx, sha: sha} do
      ref = create!(ctx, sha) |> loop_ref()
      args = %{"connect_id" => "lk1", "message_id" => "om_1"}
      assert {:ok, _} = Capabilities.call(ref, "im_api.lark.get_message", args)
      assert_received {:provider_call, _, "lark", "lark.get_message", _}

      SystemsRuntime.PersistentTerm.put({ReadSeam, :withheld}, ["lark.get_message"])

      assert {:error, "tool not available to this loop: im_api.lark.get_message"} =
               Capabilities.call(ref, "im_api.lark.get_message", args)

      refute_received {:provider_call, _, _, _, _}
    end

    test "a read revoked while its request is out returns nothing to the guest",
         %{ctx: ctx, sha: sha} do
      ref = create!(ctx, sha) |> loop_ref()
      SystemsRuntime.PersistentTerm.put({ReadSeam, :reply}, %{"message" => %{"text" => "secret"}})
      SystemsRuntime.PersistentTerm.put({ReadSeam, :revoke_in_flight}, true)

      assert {:error, "tool not available to this loop: im_api.feishu.get_message"} =
               Capabilities.call(ref, "im_api.feishu.get_message", %{
                 "connect_id" => "fs1",
                 "message_id" => "om_1"
               })

      assert_received {:provider_call, _, "feishu", "feishu.get_message", _}
    end

    test "a reply over 16 KiB once encoded keeps a valid prefix and says it was truncated",
         %{ctx: ctx, sha: sha} do
      ref = create!(ctx, sha) |> loop_ref()
      args = %{"connect_id" => "fs1", "chat_id" => "oc_1"}

      # Quotes, backslashes and CJK grow when the content is encoded again
      # in the reply: 11 KB of provider JSON passes 16 KiB as a reply.
      text = String.duplicate(~s(说"了\\), 1_200)
      big = %{"messages" => [%{"message_id" => "om_1", "text" => text}], "has_more" => false}
      raw = Jason.encode!(big)
      assert byte_size(raw) < 16 * 1024
      assert byte_size(Jason.encode!(%{"content" => raw})) > 16 * 1024
      SystemsRuntime.PersistentTerm.put({ReadSeam, :reply}, big)

      assert {:ok, payload} = Capabilities.call(ref, "im_api.feishu.get_chat_history", args)
      assert byte_size(Jason.encode!(payload)) <= 16 * 1024
      assert %{"truncated" => true, "error" => false, "content" => kept} = payload
      assert String.valid?(kept) and String.starts_with?(raw, kept)
      assert byte_size(Jason.encode!(payload)) > 15 * 1024

      # A reply that fits is passed on as it was.
      SystemsRuntime.PersistentTerm.put({ReadSeam, :reply}, %{"messages" => []})

      assert {:ok, small} = Capabilities.call(ref, "im_api.feishu.get_chat_history", args)

      assert small == %{
               "tool" => "im_api.feishu.get_chat_history",
               "error" => false,
               "content" => ~s({"messages":[]})
             }
    end

    test "a Loop that keeps reading past its budget is limited, then paused, and its guest released",
         %{ctx: ctx, sha: sha} do
      loop = create!(ctx, sha)
      id = loop["loop_id"]
      {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
      ref = loop_ref(loop)
      window = Loops.im_read_window_ms()

      exhaust_im_reads!(id, 1)

      args = %{"connect_id" => "lk1", "message_id" => "om_1"}
      assert {:error, "rate_limited"} = Capabilities.call(ref, "im_api.lark.get_message", args)
      refute_received {:provider_call, _, _, _, _}

      # Further refusals in the window write nothing.
      {:ok, limited} = Store.get(id)
      assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)
      assert {:ok, ^limited} = Store.get(id)
      assert {:error, :stale_incarnation} = Loops.admit_im_read(id, 2)

      # A program that polls without pause exhausts each window as it opens.
      # Limiting that lasts across windows for an hour pauses the Loop.
      for _ <- 1..3 do
        age!(id, window)
        exhaust_im_reads!(id, 1)
        assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)
      end

      age!(id, window)
      exhaust_im_reads!(id, 1)
      assert {:error, :budget_paused} = Loops.admit_im_read(id, 1)
      assert {:ok, %{"status" => "paused", "paused_by" => "budget"}} = Store.get(id)
      assert {:error, :not_active} = Loops.admit_im_read(id, 1)
    end

    test "a Loop that stays under its budget in a window is never paused", %{ctx: ctx, sha: sha} do
      loop = create!(ctx, sha)
      id = loop["loop_id"]
      {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
      limit = Loops.im_read_window_limit()
      half = div(limit, 2)

      exhaust_im_reads!(id, 1)
      assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)

      # The next windows end with room to spare: limiting stopped there, so
      # running out again more than an hour later only limits the Loop.
      for _ <- 1..5 do
        age!(id, Loops.im_read_window_ms())
        advance_im_reads!(id, 1, half)
      end

      advance_im_reads_from!(id, 1, half, limit)
      assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)
      assert {:ok, %{"status" => "active"}} = Store.get(id)
    end
  end

  describe "a budget window" do
    setup %{ctx: ctx, sha: sha} do
      id = create!(ctx, sha)["loop_id"]
      {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
      %{id: id}
    end

    test "a read burst after a quiet window does not continue an old limit", %{id: id} do
      exhaust_im_reads!(id, 1)
      assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)

      # A day without a read, then another burst past the limit.
      age!(id, :timer.hours(24))
      exhaust_im_reads!(id, 1)
      assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)

      # One whole window without a read ends the limiting too.
      age!(id, 2 * Loops.im_read_window_ms())
      exhaust_im_reads!(id, 1)
      assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)
      assert {:ok, %{"status" => "active"}} = Store.get(id)
    end

    test "a notification burst after a quiet day does not continue an old limit", %{id: id} do
      limit = Loops.notify_window_limit()
      for _ <- 1..limit, do: assert(:ok = Loops.admit_notification(id, 1))
      assert {:error, :rate_limited} = Loops.admit_notification(id, 1)

      {:ok, _} =
        Store.update(id, fn r ->
          day = :timer.hours(24)

          {:ok,
           Map.merge(r, %{
             "notify_window_start_ms" => r["notify_window_start_ms"] - day,
             "notify_limited_since_ms" => r["notify_limited_since_ms"] - day
           })}
        end)

      for _ <- 1..limit, do: assert(:ok = Loops.admit_notification(id, 1))
      assert {:error, :rate_limited} = Loops.admit_notification(id, 1)
      assert {:ok, %{"status" => "active"}} = Store.get(id)
    end

    test "a Loop paused for its read budget reads again once resumed", %{ctx: ctx, id: id} do
      exhaust_im_reads!(id, 1)
      assert {:error, :rate_limited} = Loops.admit_im_read(id, 1)

      # An hour of limiting within this window.
      {:ok, _} =
        Store.update(id, fn row ->
          {:ok, update_in(row, ["ifc", "im_read", "limited_since_ms"], &(&1 - :timer.hours(1)))}
        end)

      assert {:error, :budget_paused} = Loops.admit_im_read(id, 1)

      # Stop any Server started by the budget-pause lifecycle notice so adopt/1 does not race the resumed incarnation.
      SalixAgent.TestSupport.stop_all_agents()
      assert {:ok, %{"incarnation" => incarnation}} = Loops.resume(ctx.agent_id, id)
      assert :ok = Loops.admit_im_read(id, incarnation)

      assert {:ok, %{"status" => "active", "ifc" => %{"im_read" => %{"window_count" => 1}}}} =
               Store.get(id)
    end
  end

  test "a paused Loop's guest cannot write its checkpoint", %{ctx: ctx, sha: sha} do
    id = create!(ctx, sha)["loop_id"]
    {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
    assert :ok = Loops.put_checkpoint(id, 1, %{"cursor" => 1})
    assert {:ok, _} = Loops.pause(ctx.agent_id, id)
    assert {:ok, %{"incarnation" => 1}} = Store.get(id)

    assert {:error, :stale_incarnation} = Loops.put_checkpoint(id, 1, %{"cursor" => 2})
    assert {:ok, %{"cursor" => 1}} = Loops.get_checkpoint(id)
  end

  describe "transient store unavailability on Loop built-ins" do
    setup do
      previous = SystemsRuntime.get_env(:salix_agent, :loops_store_mod)

      on_exit(fn ->
        if is_nil(previous),
          do: SystemsRuntime.delete_env(:salix_agent, :loops_store_mod),
          else: SystemsRuntime.put_env(:salix_agent, :loops_store_mod, previous)
      end)

      :ok
    end

    test "next_run, checkpoint, and ack recover from transient :unavailable and bound retries", %{
      ctx: ctx,
      sha: sha
    } do
      {:ok, %{"loop_id" => id}} =
        Loops.create(ctx, %{
          "path" => "/loops/main.elf",
          "name" => "daily",
          "every_minutes" => 60
        })

      {:ok, %{"incarnation" => incarnation}} = Loops.begin_incarnation(id, "node@a", "s1")

      SystemsRuntime.put_env(:salix_agent, :loops_store_mod, FlakyStore)

      # next_run recovers when the store is briefly unavailable for two attempts.
      ref = FlakyStore.configure(2)
      assert {:ok, next_at} = Loops.next_run(id, incarnation, nil)
      assert is_integer(next_at)
      # 2 failed Store.get + 1 succeeded Store.get + 1 succeeded Store.update = 4 store calls.
      assert FlakyStore.attempts(ref) == 4
      assert {:ok, %{"next_run_at" => ^next_at}} = Store.get(id)

      # put_checkpoint, get_checkpoint, and ack_event also recover from transient :unavailable.
      ref = FlakyStore.configure(1)
      assert :ok = Loops.put_checkpoint(id, incarnation, %{"cursor" => 9})
      assert FlakyStore.attempts(ref) == 2

      ref = FlakyStore.configure(1)
      assert {:ok, %{"cursor" => 9}} = Loops.get_checkpoint(id)
      assert FlakyStore.attempts(ref) == 2

      ref = FlakyStore.configure(1)
      assert :ok = Loops.ack_event(id, incarnation, "evt_1")
      assert FlakyStore.attempts(ref) == 2

      # Persistent :unavailable stops after the bounded 4 attempts (1 initial + 3 retries).
      ref = FlakyStore.configure(10)
      assert {:error, :unavailable} = Loops.next_run(id, incarnation, nil)
      assert FlakyStore.attempts(ref) == 4

      # Non-transient errors do not retry.
      ref = FlakyStore.configure(0)
      assert {:error, :stale_incarnation} = Loops.next_run(id, incarnation + 1, nil)
      assert FlakyStore.attempts(ref) == 1

      untimed_id = create!(ctx, sha)["loop_id"]
      {:ok, %{"incarnation" => untimed_inc}} = Loops.begin_incarnation(untimed_id, "node@a", "s1")
      ref = FlakyStore.configure(0)
      assert {:error, :no_timed_trigger} = Loops.next_run(untimed_id, untimed_inc, nil)
      assert FlakyStore.attempts(ref) == 1
    end

    test "Reconciler restarts a non-zero exit caused by a transient store error on a Loop built-in",
         %{ctx: ctx, sha: sha} do
      loop = create!(ctx, sha)
      id = loop["loop_id"]
      {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")
      ref = loop_ref(loop)

      transient_status = %{
        "state" => "exited",
        "outcome" => %{"exit_code" => -5},
        "last_host_error" => %{
          "capability" => "loop.next_run",
          "message" => "next run unavailable: :unavailable"
        }
      }

      assert :ok = Reconciler.object_terminal(ref, "obj_1", transient_status)

      assert {:ok,
              %{
                "status" => "active",
                "paused_by" => nil,
                "restart_count" => 1,
                "failure" => "exited with code -5; last failed host call loop.next_run:" <> _
              }} = Store.get(id)

      # Exhausting the restart budget still transitions to failed rather than looping forever.
      for _ <- 1..Loops.restart_limit() do
        assert :ok = Reconciler.object_terminal(ref, "obj_1", transient_status)
      end

      assert {:ok, %{"status" => "failed", "restart_count" => 3}} = Store.get(id)
    end

    test "Reconciler still pauses on non-transient host errors or exit code 0", %{
      ctx: ctx,
      sha: sha
    } do
      loop1 = create!(ctx, sha)
      id1 = loop1["loop_id"]
      {:ok, _} = Loops.begin_incarnation(id1, "node@a", "s1")

      assert :ok =
               Reconciler.object_terminal(loop_ref(loop1), "obj_1", %{
                 "state" => "exited",
                 "outcome" => %{"exit_code" => -5},
                 "last_host_error" => %{
                   "capability" => "loop.next_run",
                   "message" => "this loop has no every_minutes or cron trigger"
                 }
               })

      assert {:ok, %{"status" => "paused", "paused_by" => "exited", "exit_code" => -5}} =
               Store.get(id1)

      # Adoption loads every active Loop of an Agent. Loop2 belongs to another
      # Agent, so a Server that loop1's lifecycle notice starts never loads it
      # between its begin_incarnation and its terminal status.
      loop2 = create!(new_agent_ctx!(), sha)
      id2 = loop2["loop_id"]
      {:ok, _} = Loops.begin_incarnation(id2, "node@a", "s1")

      assert :ok =
               Reconciler.object_terminal(loop_ref(loop2), "obj_2", %{
                 "state" => "exited",
                 "outcome" => %{"exit_code" => 0},
                 "last_host_error" => %{
                   "capability" => "loop.next_run",
                   "message" => "next run unavailable: :unavailable"
                 }
               })

      assert {:ok, %{"status" => "paused", "paused_by" => "exited", "exit_code" => 0}} =
               Store.get(id2)
    end

    test "check_incarnation, admit_notification, admit_im_read, and record_run recover from transient :unavailable without misreporting stale incarnation",
         %{ctx: ctx, sha: sha} do
      loop = create!(ctx, sha)
      id = loop["loop_id"]
      {:ok, %{"incarnation" => incarnation}} = Loops.begin_incarnation(id, "node@a", "s1")
      ref = loop_ref(loop)

      SystemsRuntime.put_env(:salix_agent, :loops_store_mod, FlakyStore)

      # Brief store outages recover inside idempotent check_incarnation and record_run.
      ref_check = FlakyStore.configure(2)
      assert :ok = Loops.check_incarnation(id, incarnation)
      assert FlakyStore.attempts(ref_check) == 3

      ref_run = FlakyStore.configure(1)
      assert :ok = Loops.record_run(id, incarnation, "loop:#{id}:poll:1")
      assert FlakyStore.attempts(ref_run) == 2

      # Replaying a previously recorded run source after an intervening event must not
      # double-count toward max_runs (including pre-upgrade rows that only hold last_run_source),
      # while a delivered wake whose record_run never committed still gets counted once on duplicate replay.
      SystemsRuntime.put_env(:salix_agent, :loops_store_mod, Store)
      prev_adapter = SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter)
      dedup_agent = DedupDeliveryProbe.reset()
      SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, DedupDeliveryProbe)

      on_exit(fn ->
        if Process.alive?(dedup_agent), do: Agent.stop(dedup_agent)
        SystemsRuntime.PersistentTerm.erase({DedupDeliveryProbe, :seen})
        restore(:salix_agent, :loop_authorization_adapter, prev_adapter)
      end)

      capped = create!(ctx, sha)
      capped_id = capped["loop_id"]
      {:ok, _} = Store.update(capped_id, &{:ok, Map.put(&1, "max_runs", 3)})
      {:ok, %{"incarnation" => capped_inc}} = Loops.begin_incarnation(capped_id, "node@a", "s1")
      capped_ref = loop_ref(capped) |> Map.put(:read_only, false)

      assert {:ok, %{"status" => "queued"}} =
               Capabilities.call(capped_ref, "agent.notify", %{
                 "content" => "A",
                 "dedup_key" => "poll:7"
               })

      # Simulate a pre-upgrade row that only has last_run_source (no ifc.run_sources yet).
      {:ok, _} =
        Store.update(capped_id, fn row ->
          {:ok, Map.put(row, "ifc", Map.delete(row["ifc"] || %{}, "run_sources"))}
        end)

      assert {:ok, %{"status" => "queued"}} =
               Capabilities.call(capped_ref, "agent.notify", %{
                 "content" => "E",
                 "dedup_key" => "event:E"
               })

      # Delayed duplicate replay of poll:7 after event:E returns duplicate and keeps run_count at 2 (not 3).
      assert {:ok, %{"status" => "duplicate"}} =
               Capabilities.call(capped_ref, "agent.notify", %{
                 "content" => "A",
                 "dedup_key" => "poll:7"
               })

      assert {:ok, %{"status" => "active", "run_count" => 2}} = Store.get(capped_id)

      # A wake that was delivered earlier but never recorded (delivery returned duplicate)
      # still backfills once and ends the Loop at max_runs = 3.
      assert {:ok, %{"status" => "duplicate"}} =
               Capabilities.call(capped_ref, "agent.notify", %{
                 "content" => "unrecorded",
                 "dedup_key" => "unrecorded-duplicate"
               })

      assert {:ok, %{"status" => "ended", "ended_reason" => "max_runs", "run_count" => 3}} =
               Store.get(capped_id)

      assert is_integer(capped_inc)
      restore(:salix_agent, :loop_authorization_adapter, prev_adapter)

      # Non-idempotent budget admission never blind-retries :unavailable, so a lost commit ack
      # cannot double-count or turn a valid final slot into :rate_limited.
      SystemsRuntime.put_env(:salix_agent, :loops_store_mod, Store)
      for _ <- 1..5, do: assert(:ok = Loops.admit_notification(id, incarnation))

      SystemsRuntime.put_env(:salix_agent, :loops_store_mod, CommitThenFailStore)
      ref_notify = CommitThenFailStore.reset()
      assert {:error, :unavailable} = Loops.admit_notification(id, incarnation)
      assert CommitThenFailStore.attempts(ref_notify) == 1
      assert {:ok, %{"notify_window_count" => 6}} = Store.get(id)

      ref_read = CommitThenFailStore.reset()
      assert {:error, :unavailable} = Loops.admit_im_read(id, incarnation)
      assert CommitThenFailStore.attempts(ref_read) == 1
      assert {:ok, row} = Store.get(id)
      assert get_in(row, ["ifc", "im_read", "window_count"]) == 1

      # Persistent store unavailability surfaces as incarnation check unavailable (transient),
      # never as a false "is no longer current" stale-incarnation error.
      SystemsRuntime.put_env(:salix_agent, :loops_store_mod, FlakyStore)
      ref_outage = FlakyStore.configure(10)
      assert {:error, :unavailable} = Loops.check_incarnation(id, incarnation)
      assert FlakyStore.attempts(ref_outage) == 4

      FlakyStore.configure(10)

      assert {:error, "incarnation check unavailable: :unavailable"} =
               Capabilities.call(Map.put(ref, :read_only, false), "loop.log", %{"message" => "hi"})

      assert Capabilities.transient_exit_error?(%{
               "capability" => "loop.log",
               "message" => "incarnation check unavailable: :unavailable"
             })

      # A genuine incarnation mismatch still returns stale_incarnation and is NOT transient.
      FlakyStore.configure(0)
      assert {:error, :stale_incarnation} = Loops.check_incarnation(id, incarnation + 1)

      assert {:error, "loop incarnation 2 is no longer current"} =
               Capabilities.call(
                 ref |> Map.put(:incarnation, incarnation + 1) |> Map.put(:read_only, false),
                 "loop.log",
                 %{"message" => "hi"}
               )

      refute Capabilities.transient_exit_error?(%{
               "capability" => "agent.notify",
               "message" => "loop incarnation 2 is no longer current"
             })
    end

    test "Reconciler restarts non-zero exits on transient agent.notify and control-plane failures, and pauses on permanent notify failures",
         %{sha: sha} do
      for {capability, message} <- [
            {"agent.notify",
             "delivery failed: %DBConnection.ConnectionError{message: \"connection not available and request was dropped from queue after 101ms\"}"},
            {"agent.notify",
             "capability crashed: {%DBConnection.ConnectionError{message: \"connection not available\"}, [{Ecto, :get, 2, []}]}"},
            {"loop.state.put",
             "capability crashed: {{:timeout, {GenServer, :call, []}}, [{GenServer, :call, 3, []}]}"},
            {"agent.notify", "delivery failed: :proactive_authorization_unavailable"},
            {"agent.notify", "delivery failed: :timeout"},
            {"agent.notify", "delivery failed: :mail_operation_pending"},
            {"agent.notify", "incarnation check unavailable: :unavailable"},
            {"agent.notify", "dependency admission is saturated"},
            {"agent.notify", "notification refused: :unavailable"}
          ] do
        loop = create!(new_agent_ctx!(), sha)
        id = loop["loop_id"]
        {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")

        assert :ok =
                 Reconciler.object_terminal(loop_ref(loop), "obj_t", %{
                   "state" => "exited",
                   "outcome" => %{"exit_code" => 2},
                   "last_host_error" => %{"capability" => capability, "message" => message}
                 })

        assert {:ok, %{"status" => "active", "paused_by" => nil, "restart_count" => 1}} =
                 Store.get(id)
      end

      for {capability, message} <- [
            {"agent.notify", "target session is not deliverable"},
            {"agent.notify", "notification budget exhausted; loop paused"},
            {"agent.notify", "loop incarnation 1 is no longer current"},
            {"agent.notify", "rate_limited"},
            {"agent.notify", "capability crashed: {%RuntimeError{message: \"bug\"}, []}"}
          ] do
        loop = create!(new_agent_ctx!(), sha)
        id = loop["loop_id"]
        {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")

        assert :ok =
                 Reconciler.object_terminal(loop_ref(loop), "obj_p", %{
                   "state" => "exited",
                   "outcome" => %{"exit_code" => 2},
                   "last_host_error" => %{"capability" => capability, "message" => message}
                 })

        assert {:ok, %{"status" => "paused", "paused_by" => "exited", "exit_code" => 2}} =
                 Store.get(id)
      end
    end

    test "Reconciler restarts non-zero exits on transient :owner_unreachable agent.notify failures",
         %{sha: sha} do
      delivery_failed = fn reason ->
        "delivery failed: " <> (inspect(reason) |> String.slice(0, 256))
      end

      for {capability, message} <- [
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c", %ErlangError{original: {:erpc, :timeout}, reason: nil}}
             )},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                %ErlangError{original: {:erpc, :noconnection}, reason: nil}}
             )},
            {"agent.notify", delivery_failed.({:owner_unreachable, "g:c", :not_connected})},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                {{%RuntimeError{
                    message:
                      "Finch was unable to provide a connection within the timeout of 5000ms"
                  }, []}, {GenServer, :call, [:owner, :deliver, 5000]}}}
             )},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                {:timeout, {GenServer, :call, [:owner, :deliver, 5000]}}}
             )},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                {{%RuntimeError{
                    message:
                      "Finch was unable to provide a connection within the timeout of 5000ms"
                  }, List.duplicate({:mod, :fun, 1, [file: ~c"a.ex", line: 1]}, 8)},
                 {GenServer, :call, [:owner, :deliver, 5000]}}}
             )},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                {{%DBConnection.ConnectionError{message: "connection not available"}, []},
                 {GenServer, :call, [:owner, :deliver, 5000]}}}
             )}
          ] do
        loop = create!(new_agent_ctx!(), sha)
        id = loop["loop_id"]
        {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")

        assert :ok =
                 Reconciler.object_terminal(loop_ref(loop), "obj_t", %{
                   "state" => "exited",
                   "outcome" => %{"exit_code" => 2},
                   "last_host_error" => %{"capability" => capability, "message" => message}
                 })

        assert {:ok, %{"status" => "active", "paused_by" => nil, "restart_count" => 1}} =
                 Store.get(id)
      end
    end

    test "Reconciler pauses on non-transient :owner_unreachable exception failures",
         %{sha: sha} do
      delivery_failed = fn reason ->
        "delivery failed: " <> (inspect(reason) |> String.slice(0, 256))
      end

      for {capability, message} <- [
            {"agent.notify",
             delivery_failed.({:owner_unreachable, "g:c", :unsupported_mail_dismiss})},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                %FunctionClauseError{module: Enum, function: :map, arity: 2}}
             )},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                {{%ArgumentError{message: "bad argument"}, []},
                 {GenServer, :call, [:owner, :deliver, 5000]}}}
             )}
          ] do
        loop = create!(new_agent_ctx!(), sha)
        id = loop["loop_id"]
        {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")

        assert :ok =
                 Reconciler.object_terminal(loop_ref(loop), "obj_p", %{
                   "state" => "exited",
                   "outcome" => %{"exit_code" => 2},
                   "last_host_error" => %{"capability" => capability, "message" => message}
                 })

        assert {:ok, %{"status" => "paused", "paused_by" => "exited", "exit_code" => 2}} =
                 Store.get(id)
      end
    end

    test "Reconciler pauses on invalid shutdown config, truncated suffix, and non-notify :owner_unreachable failures",
         %{sha: sha} do
      delivery_failed = fn reason ->
        "delivery failed: " <> (inspect(reason) |> String.slice(0, 256))
      end

      for {capability, message} <- [
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                {{:shutdown, {:failed_to_start_child, :worker, :invalid_config}},
                 {GenServer, :call, [:owner, :deliver, 5000]}}}
             )},
            {"agent.notify",
             delivery_failed.(
               {:owner_unreachable, "g:c",
                %ArgumentError{
                  message: String.duplicate("x", 178) <> "unavailable: :unavailable"
                }}
             )},
            {"loop.state.put",
             delivery_failed.(
               {:owner_unreachable, "g:c", %ErlangError{original: {:erpc, :timeout}, reason: nil}}
             )}
          ] do
        loop = create!(new_agent_ctx!(), sha)
        id = loop["loop_id"]
        {:ok, _} = Loops.begin_incarnation(id, "node@a", "s1")

        assert :ok =
                 Reconciler.object_terminal(loop_ref(loop), "obj_p", %{
                   "state" => "exited",
                   "outcome" => %{"exit_code" => 2},
                   "last_host_error" => %{"capability" => capability, "message" => message}
                 })

        assert {:ok, %{"status" => "paused", "paused_by" => "exited", "exit_code" => 2}} =
                 Store.get(id)
      end
    end
  end

  test "update_trigger updates active and paused timed Loops safely, fences old incarnation, and refuses invalid states",
       %{ctx: ctx, sha: sha} do
    now = SystemsClock.system_time(:millisecond)

    {active_sha, active_path} =
      if SalixAgent.SpinfoamFixture.available?() do
        elf = SalixAgent.SpinfoamFixture.compile!(SalixAgent.Loops.Reflection.program())
        path = "/loops/update-trigger-test.elf"
        :ok = put_file!(ctx.agent_id, path, elf)
        {:crypto.hash(:sha256, elf) |> Base.encode16(case: :lower), path}
      else
        {sha, "/loops/main.elf"}
      end

    {:ok, active} =
      Loops.create(ctx, %{
        "path" => active_path,
        "name" => "timed loop",
        "every_minutes" => 120
      })

    assert active["artifact_sha256"] == active_sha
    id = active["loop_id"]
    {:ok, before_row} = Store.get(id)
    old_inc = before_row["incarnation"] || 0

    # Active Loop: 120 -> 30 minutes bumps incarnation and sets strictly future next_run_at.
    assert {:ok, updated} = Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 30})
    assert updated["trigger"] == %{"every_minutes" => 30}
    {:ok, after_row} = Store.get(id)
    assert after_row["incarnation"] > old_inc
    assert is_integer(after_row["next_run_at"]) and after_row["next_run_at"] > now

    # Old incarnation is fenced on both next_run and record_run.
    assert {:error, :stale_incarnation} = Loops.next_run(id, old_inc, nil)
    assert {:error, :stale_incarnation} = Loops.record_run(id, old_inc, "due:#{old_inc}")

    # Stop any background owner-wake adoption before exercising durable next_run directly.
    SalixAgent.TestSupport.stop_all_agents()
    :sys.get_state(Reconciler)

    # New incarnation receives the exact recomputed future next_run_at without catch-up.
    {:ok, %{"incarnation" => fresh_inc, "next_run_at" => expected_next}} =
      Loops.begin_incarnation(id, "test@node", "s1")

    assert {:ok, ^expected_next} = Loops.next_run(id, fresh_inc, nil)

    # Active Loop -> daily cron with timezone also bumps incarnation and computes future window.
    assert {:ok, cron_updated} =
             Loops.update_trigger(ctx.agent_id, id, %{
               "cron" => "0 9 * * *",
               "timezone" => "Asia/Shanghai"
             })

    assert cron_updated["trigger"] == %{"cron" => "0 9 * * *", "timezone" => "Asia/Shanghai"}
    {:ok, cron_row} = Store.get(id)
    assert cron_row["incarnation"] > fresh_inc
    assert cron_row["next_run_at"] > now

    # Out-of-range every_minutes and missing/invalid triggers are refused.
    assert {:error, {:invalid, "every_minutes"}} =
             Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 4})

    assert {:error, {:invalid, "every_minutes"}} =
             Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 1441})

    assert {:error, {:invalid, "trigger"}} = Loops.update_trigger(ctx.agent_id, id, %{})

    assert {:error, {:invalid, "cron"}} =
             Loops.update_trigger(ctx.agent_id, id, %{"cron" => "not a cron", "timezone" => "UTC"})

    # Paused Loop with old started_at & last_run_at: edit trigger clears next_run_at;
    # resuming schedules a strictly future window > now (no historical catch-up!).
    assert {:ok, _} = Loops.pause(ctx.agent_id, id)
    three_days_ago = now - 3 * 86_400_000
    one_day_ago = now - 86_400_000

    {:ok, _} =
      Store.update(id, fn row ->
        {:ok,
         Map.merge(row, %{
           "started_at" => three_days_ago,
           "created_at" => three_days_ago,
           "last_run_at" => one_day_ago
         })}
      end)

    assert {:ok, paused_updated} =
             Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 15})

    assert paused_updated["trigger"] == %{"every_minutes" => 15}
    {:ok, paused_row} = Store.get(id)
    assert is_nil(paused_row["next_run_at"])

    assert {:ok, _resumed} = Loops.resume(ctx.agent_id, id)
    SalixAgent.TestSupport.stop_all_agents()
    :sys.get_state(Reconciler)
    {:ok, resumed_row} = Store.get(id)
    assert is_integer(resumed_row["next_run_at"]) and resumed_row["next_run_at"] > now

    {:ok, %{"incarnation" => resumed_inc, "next_run_at" => resumed_expected}} =
      Loops.begin_incarnation(id, "test@node", "s2")

    assert {:ok, ^resumed_expected} = Loops.next_run(id, resumed_inc, nil)

    # Archived, ended, pending, and event-driven Loops are refused.
    assert {:ok, _} = Loops.pause(ctx.agent_id, id, "archive")

    assert {:error, :agent_archived} =
             Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 30})

    assert {:ok, _} = Loops.end_owned(ctx.agent_id, id)

    assert {:error, {:not_active, "ended"}} =
             Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 30})

    {:ok, agent} = SalixAgent.Control.get(ctx.agent_id)

    assert {:ok, %{"loop_id" => pending_id}} =
             Loops.request_task_loop(%{
               "agent_id" => ctx.agent_id,
               "group_id" => agent["group_id"],
               "tenant_id" => agent["tenant_id"],
               "task_conversation_id" => "cnv_pending_trigger_test",
               "trigger" => %{"every_minutes" => 60}
             })

    assert {:error, {:not_active, "pending"}} =
             Loops.update_trigger(ctx.agent_id, pending_id, %{"every_minutes" => 30})

    event_loop = create!(ctx, sha, %{})

    assert {:error, :no_timed_trigger} =
             Loops.update_trigger(ctx.agent_id, event_loop["loop_id"], %{"every_minutes" => 30})
  end

  defmodule EndsAtRaceStore do
    @key {__MODULE__, :hook}

    def arm(loop_id, hook) do
      SystemsRuntime.PersistentTerm.put(@key, {loop_id, hook})
    end

    def disarm do
      SystemsRuntime.PersistentTerm.erase(@key)
    end

    def get(loop_id) do
      result = Store.get(loop_id)

      case SystemsRuntime.PersistentTerm.get(@key, nil) do
        {^loop_id, hook} ->
          disarm()
          hook.()

        _ ->
          :ok
      end

      result
    end

    def update(loop_id, fun), do: Store.update(loop_id, fun)
  end

  test "next_run ends_at race fences stale incarnation when update_trigger shortens cadence", %{
    ctx: ctx,
    sha: sha
  } do
    now = SystemsClock.system_time(:millisecond)
    ends_at = now + 60 * 60_000

    {:ok, loop} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "ends_at race loop",
        "every_minutes" => 120,
        "ends_at" => ends_at
      })

    assert loop["artifact_sha256"] == sha
    id = loop["loop_id"]
    {:ok, %{"incarnation" => old_inc}} = Store.get(id)

    prev_store = SystemsRuntime.get_env(:salix_agent, :loops_store_mod)
    SystemsRuntime.put_env(:salix_agent, :loops_store_mod, EndsAtRaceStore)

    on_exit(fn ->
      EndsAtRaceStore.disarm()

      if prev_store,
        do: SystemsRuntime.put_env(:salix_agent, :loops_store_mod, prev_store),
        else: SystemsRuntime.delete_env(:salix_agent, :loops_store_mod)
    end)

    # Between next_run reading the row (where 120m next >= ends_at) and
    # attempting to end it, update_trigger shortens the cadence to 15m (well
    # before ends_at) and bumps incarnation.
    EndsAtRaceStore.arm(id, fn ->
      assert {:ok, %{"trigger" => %{"every_minutes" => 15}}} =
               Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 15})
    end)

    assert {:error, :stale_incarnation} = Loops.next_run(id, old_inc, now)

    {:ok, after_row} = Store.get(id)
    assert after_row["status"] == "active"
    assert after_row["trigger"] == %{"every_minutes" => 15}
    assert after_row["incarnation"] > old_inc
    assert after_row["next_run_at"] < ends_at
  end

  test "update_trigger fences stale incarnation host calls and records lock-accurate previous_trigger",
       %{ctx: ctx} do
    {:ok, loop} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "incarnation fence loop",
        "every_minutes" => 60
      })

    id = loop["loop_id"]
    {:ok, %{"incarnation" => old_inc}} = Store.get(id)

    assert {:ok, updated} = Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 15})
    assert updated["previous_trigger"] == %{"every_minutes" => 60}
    SalixAgent.TestSupport.stop_all_agents()
    :sys.get_state(Reconciler)
    {:ok, %{"incarnation" => new_inc}} = Store.get(id)
    assert new_inc > old_inc

    # Old-incarnation next_run, admit_notification, and record_run are all fenced.
    assert {:error, :stale_incarnation} = Loops.next_run(id, old_inc, nil)
    assert {:error, :stale_incarnation} = Loops.admit_notification(id, old_inc)

    assert {:error, :stale_incarnation} =
             Loops.record_run(id, old_inc, "loop:#{id}:stale_old")

    # New incarnation admits and records cleanly once.
    new_source = "loop:#{id}:new_inc_1"
    assert :ok = Loops.admit_notification(id, new_inc)
    assert :ok = Loops.record_run(id, new_inc, new_source)
    {:ok, final_row} = Store.get(id)
    assert final_row["run_count"] == 1
    assert final_row["last_run_source"] == new_source
  end

  test "reschedule_on_resume applies on readmit without skipping first window of unedited paused Loops",
       %{ctx: ctx} do
    now = SystemsClock.system_time(:millisecond)

    # 1. A paused Loop whose trigger was edited gets rescheduled on readmit (e.g. device reconnect).
    {:ok, edited} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "readmit edited loop",
        "every_minutes" => 60
      })

    edited_id = edited["loop_id"]
    device_id = "dev_readmit_test"
    {:ok, _} = Loops.pause(ctx.agent_id, edited_id, "device:" <> device_id)

    {:ok, _} =
      Store.update(edited_id, fn row ->
        {:ok,
         Map.merge(row, %{
           "started_at" => now - 3 * 86_400_000,
           "created_at" => now - 3 * 86_400_000,
           "last_run_at" => now - 86_400_000
         })}
      end)

    assert {:ok, _} = Loops.update_trigger(ctx.agent_id, edited_id, %{"every_minutes" => 20})
    {:ok, edited_paused} = Store.get(edited_id)
    assert get_in(edited_paused, ["ifc", "reschedule_on_resume"]) == true
    assert is_nil(edited_paused["next_run_at"])

    {:ok, agent} = SalixAgent.Control.get(ctx.agent_id)

    assert :ok =
             Loops.device_connected(%{"group_id" => agent["group_id"], "device_id" => device_id})

    {:ok, edited_resumed} = Store.get(edited_id)
    assert edited_resumed["status"] == "active"
    assert is_integer(edited_resumed["next_run_at"]) and edited_resumed["next_run_at"] > now
    refute Map.has_key?(edited_resumed["ifc"] || %{}, "reschedule_on_resume")

    # 2. A freshly-created Loop paused before its first next_run (without trigger edit)
    # keeps next_run_at == nil on resume so its initial window is not skipped.
    {:ok, fresh} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "unedited fresh loop",
        "every_minutes" => 60
      })

    fresh_id = fresh["loop_id"]
    assert {:ok, _} = Loops.pause(ctx.agent_id, fresh_id)

    {:ok, _} =
      Store.update(fresh_id, fn row ->
        {:ok, Map.put(row, "next_run_at", nil)}
      end)

    assert {:ok, _} = Loops.resume(ctx.agent_id, fresh_id)
    {:ok, fresh_resumed} = Store.get(fresh_id)
    assert fresh_resumed["status"] == "active"
    assert is_nil(fresh_resumed["next_run_at"])
  end

  test "update_trigger rejects non-5-field and unmatchable crons in both active and paused states, and handles DST fall-back strictly in the future",
       %{ctx: ctx} do
    {:ok, loop} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "cron validation & DST loop",
        "every_minutes" => 60
      })

    id = loop["loop_id"]

    # Active state: reject @reboot, 6-field cron, and impossible date (Feb 30).
    for bad_cron <- ["@reboot", "@daily", "0 0 30 2 *", "0 0 1 1 * 2030"] do
      assert {:error, {:invalid, "cron"}} =
               Loops.update_trigger(ctx.agent_id, id, %{"cron" => bad_cron, "timezone" => "UTC"})
    end

    assert {:ok, %{"trigger" => %{"every_minutes" => 60}}} = Store.get(id)

    # Paused state: reject the exact same invalid crons without mutating stored trigger.
    assert {:ok, _} = Loops.pause(ctx.agent_id, id)

    for bad_cron <- ["@reboot", "0 0 30 2 *"] do
      assert {:error, {:invalid, "cron"}} =
               Loops.update_trigger(ctx.agent_id, id, %{"cron" => bad_cron, "timezone" => "UTC"})
    end

    assert {:ok, %{"trigger" => %{"every_minutes" => 60}, "status" => "paused"}} = Store.get(id)
    assert {:ok, _} = Loops.resume(ctx.agent_id, id)

    # DST fall-back in America/New_York:
    # 1. Exact 2026-11-01 06:15:00Z (SECOND 01:15 EST): cron "30 1 * * *" resolves
    #    ambiguously to 05:30:00Z (<= 06:15:00Z); next_strictly_after advances to 2026-11-02T06:30:00Z.
    dst_2026_ms = DateTime.to_unix(~U[2026-11-01 06:15:00Z], :millisecond)

    assert {:ok, dst_2026_next} =
             Loops.next_strictly_after(
               %{"cron" => "30 1 * * *", "timezone" => "America/New_York"},
               dst_2026_ms
             )

    assert dst_2026_next > dst_2026_ms
    assert dst_2026_next == DateTime.to_unix(~U[2026-11-02 06:30:00Z], :millisecond)

    # 2. End-to-end update_trigger across the next future America/New_York DST
    #    fall-back (first Sunday of November, 06:15:00Z = SECOND 01:15 EST via
    #    last_run_at anchor) produces a strictly future next_run_at (next day 06:30:00Z).
    now_dt = SystemsClock.utc_now()

    first_sunday_of_nov = fn year ->
      nov1 = Date.new!(year, 11, 1)
      Date.add(nov1, rem(7 - Date.day_of_week(nov1), 7))
    end

    this_year_sunday = first_sunday_of_nov.(now_dt.year)
    this_year_candidate = DateTime.new!(this_year_sunday, ~T[06:15:00], "Etc/UTC")

    dst_sunday =
      if DateTime.compare(this_year_candidate, now_dt) == :gt,
        do: this_year_sunday,
        else: first_sunday_of_nov.(now_dt.year + 1)

    dst_fallback_ms =
      dst_sunday |> DateTime.new!(~T[06:15:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)

    expected_dst_next_ms =
      dst_sunday
      |> Date.add(1)
      |> DateTime.new!(~T[06:30:00], "Etc/UTC")
      |> DateTime.to_unix(:millisecond)

    {:ok, _} = Store.update(id, fn row -> {:ok, Map.put(row, "last_run_at", dst_fallback_ms)} end)

    assert {:ok, dst_updated} =
             Loops.update_trigger(ctx.agent_id, id, %{
               "cron" => "30 1 * * *",
               "timezone" => "America/New_York"
             })

    assert is_integer(dst_updated["next_run_at"])
    assert dst_updated["next_run_at"] > dst_fallback_ms
    assert dst_updated["next_run_at"] == expected_dst_next_ms
  end

  test "record_run settles max_runs atomically for active and paused Loops and keeps last_run_at monotonic",
       %{ctx: ctx} do
    now = SystemsClock.system_time(:millisecond)

    # 1. Active Loop reaching max_runs ends in the same transaction; subsequent record_run returns :ended.
    {:ok, loop_a} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "max_runs active",
        "every_minutes" => 60
      })

    id_a = loop_a["loop_id"]
    future_last_run = now + 60_000

    {:ok, _} =
      Store.update(id_a, fn row ->
        {:ok, Map.merge(row, %{"max_runs" => 1, "last_run_at" => future_last_run})}
      end)

    {:ok, %{"incarnation" => inc_a}} = Store.get(id_a)
    assert :ok = Loops.record_run(id_a, inc_a, "loop:#{id_a}:src_1")

    {:ok, ended_a} = Store.get(id_a)
    assert ended_a["run_count"] == 1
    assert ended_a["last_run_at"] == future_last_run
    assert ended_a["status"] == "ended"
    assert ended_a["ended_reason"] == "max_runs"
    assert {:error, :ended} = Loops.record_run(id_a, inc_a, "loop:#{id_a}:src_2")

    # 2. Paused Loop with matching incarnation reaching max_runs also settles atomically to ended.
    {:ok, loop_b} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "max_runs paused",
        "every_minutes" => 60
      })

    id_b = loop_b["loop_id"]
    {:ok, _} = Store.update(id_b, fn row -> {:ok, Map.put(row, "max_runs", 1)} end)
    assert {:ok, _} = Loops.pause(ctx.agent_id, id_b)
    {:ok, %{"incarnation" => inc_b, "status" => "paused"}} = Store.get(id_b)

    assert :ok = Loops.record_run(id_b, inc_b, "loop:#{id_b}:src_1")
    {:ok, ended_b} = Store.get(id_b)
    assert ended_b["run_count"] == 1
    assert ended_b["status"] == "ended"
    assert ended_b["ended_reason"] == "max_runs"
  end

  test "next_run consumes reschedule_on_resume after direct activate_record even with a stale integer cursor",
       %{ctx: ctx} do
    now = SystemsClock.system_time(:millisecond)

    {:ok, loop} =
      Loops.create(ctx, %{
        "path" => "/loops/main.elf",
        "name" => "widget archived rebind loop",
        "every_minutes" => 60
      })

    id = loop["loop_id"]
    assert {:ok, _} = Loops.pause(ctx.agent_id, id, "widget_archived")

    {:ok, _} =
      Store.update(id, fn row ->
        {:ok,
         Map.merge(row, %{
           "started_at" => now - 3 * 86_400_000,
           "created_at" => now - 3 * 86_400_000,
           "last_run_at" => nil
         })}
      end)

    assert {:ok, _} = Loops.update_trigger(ctx.agent_id, id, %{"every_minutes" => 25})
    {:ok, paused} = Store.get(id)
    assert get_in(paused, ["ifc", "reschedule_on_resume"]) == true
    assert is_nil(paused["next_run_at"])

    # Simulate SalixStore.Loops.reactivate_for_widget calling activate_record directly
    # (bypassing SalixAgent.Loops.activate/3).
    {:ok, reactivated} =
      Store.update(id, fn current ->
        {:ok, Store.activate_record(current, now)}
      end)

    assert reactivated["status"] == "active"
    assert is_nil(reactivated["next_run_at"])
    assert get_in(reactivated, ["ifc", "reschedule_on_resume"]) == true

    # Even when the guest passes a stale integer after_ms cursor (1 hour ago),
    # next_run ignores it while reschedule_on_resume is set, computes a strictly
    # future window, and atomically clears reschedule_on_resume.
    assert {:ok, next} = Loops.next_run(id, reactivated["incarnation"], now - 3_600_000)
    assert next > now

    {:ok, after_next} = Store.get(id)
    assert after_next["next_run_at"] == next
    refute Map.has_key?(after_next["ifc"] || %{}, "reschedule_on_resume")
  end

  # Exercises window open/rollover on the first call, advances the in-window
  # counter to `target - 1`, and crosses the exact `target` boundary via
  # `admit_im_read/2` without hundreds of identical row-update roundtrips.
  defp exhaust_im_reads!(id, incarnation) do
    advance_im_reads!(id, incarnation, Loops.im_read_window_limit())
  end

  defp advance_im_reads!(id, incarnation, target) when target >= 2 do
    assert :ok = Loops.admit_im_read(id, incarnation)
    advance_im_reads_from!(id, incarnation, 1, target)
  end

  defp advance_im_reads_from!(id, incarnation, expected_current, target)
       when target > expected_current do
    if target - 1 > expected_current do
      {:ok, _} =
        Store.update(id, fn row ->
          assert get_in(row, ["ifc", "im_read", "window_count"]) == expected_current
          {:ok, put_in(row, ["ifc", "im_read", "window_count"], target - 1)}
        end)
    end

    assert :ok = Loops.admit_im_read(id, incarnation)
  end

  # Moves the Loop's read window `ms` into the past, as that much time passing.
  defp age!(id, ms) do
    {:ok, _} =
      Store.update(id, fn row ->
        window =
          Map.new(row["ifc"]["im_read"], fn
            {key, stamp} when is_integer(stamp) and key != "window_count" -> {key, stamp - ms}
            other -> other
          end)

        {:ok, put_in(row, ["ifc", "im_read"], window)}
      end)

    :ok
  end

  defp loop_ref(loop) do
    {:ok, record} = Store.get(loop["loop_id"])

    %{
      loop_id: record["id"],
      incarnation: record["incarnation"],
      agent_id: record["agent_id"],
      session_id: record["session_id"],
      tenant_id: record["tenant_id"],
      group_id: record["group_id"],
      task_conversation_id: record["task_conversation_id"],
      name: record["name"],
      creator: SalixAgent.Loops.creator(record),
      read_only: SalixAgent.Loops.read_only?(record)
    }
  end

  # A Comma person's own message, as a Comma user chat delivers it.
  defp person_origin(user),
    do: %{"provider" => "internal", "source_actor_type" => "user", "participant_id" => user}
end
