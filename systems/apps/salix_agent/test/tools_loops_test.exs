defmodule SalixAgent.Tools.LoopsTest do
  @moduledoc """
  The `loop.*` tool surface: registration, schemas, the read/write
  classification, and the error paths a model sees without a spinfoam child.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.Loops, as: LoopTools
  alias SalixStore.{HomeSpaces, HomeWidgets, S3.Fake}

  defmodule TaskOwnerStub do
    @behaviour SalixAgent.Loops.TaskOwner

    @impl true
    def loop_worker(_loop), do: {:error, :task_worker_missing}
    @impl true
    def loop_ended(_, _), do: :ok
    @impl true
    def loop_wake(_, _, _), do: {:ok, :created}
    @impl true
    def loop_quiet(loop, agent_id, session_id, source_ids) do
      send(self(), {:loop_quiet, loop, agent_id, session_id, source_ids})
      Process.get(:loop_quiet_reply, {:ok, 7})
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    previous_owner = SystemsRuntime.get_env(:salix_agent, :loop_task_owner_mod)
    SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, TaskOwnerStub)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if previous_owner,
        do: SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, previous_owner),
        else: SystemsRuntime.delete_env(:salix_agent, :loop_task_owner_mod)
    end)

    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()
    if SystemsRuntime.Proc.whereis(Fake), do: Fake.reset(), else: start_supervised!(Fake)
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM agent_loop_acks) DELETE FROM agent_loops")

    on_exit(fn ->
      SalixStore.Repo.query!("WITH _a AS (DELETE FROM agent_loop_acks) DELETE FROM agent_loops")

      if prev_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id, %{"role" => "worker"})
    {:ok, ctx: %{agent_id: agent_id, session_id: SalixStore.Ids.new_session_id(), role: "worker"}}
  end

  @tag :spinfoam
  @tag skip:
         if(File.exists?(SalixAgent.SpinfoamFixture.binary()),
           do: false,
           else: "spinfoam binary unavailable"
         )
  @tag :spinfoam
  @tag skip:
         if(SalixAgent.SpinfoamFixture.available?(),
           do: false,
           else: "spinfoam binary unavailable"
         )

  defp put_file!(agent_id, path, content) do
    {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(agent_id, path, content)

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        agent_id,
        "tools-loops-test:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [event]
      )

    :ok
  end

  test "loop.create explains a missing file and manages an owned loop", %{ctx: ctx} do
    assert_raise RuntimeError, ~r/no file at \/loops\/missing.elf/, fn ->
      LoopTools.create(%{"path" => "/loops/missing.elf"}, ctx)
    end

    :ok = put_file!(ctx.agent_id, "/loops/main.elf", <<0x7F, ?E, ?L, ?F>>)

    created =
      Jason.decode!(
        LoopTools.create(
          %{"path" => "/loops/main.elf", "name" => "n"},
          ctx
        )
      )

    assert created["status"] == "active"

    listed = Jason.decode!(LoopTools.list(%{}, ctx))
    assert [%{"loop_id" => loop_id}] = listed

    shown = Jason.decode!(LoopTools.get(%{"loop_id" => loop_id}, ctx))
    assert shown["name"] == "n"

    assert_raise RuntimeError, ~r/loop not found/, fn ->
      LoopTools.get(%{"loop_id" => "lop1_0"}, ctx)
    end

    assert_raise RuntimeError, ~r/'loop_id' is required/, fn -> LoopTools.pause(%{}, ctx) end

    paused = Jason.decode!(LoopTools.pause(%{"loop_id" => loop_id}, ctx))
    assert paused["paused_by"] == "user"

    assert_raise RuntimeError, ~r/loop is paused/, fn ->
      LoopTools.send_event(%{"loop_id" => loop_id, "topic" => "t"}, ctx)
    end

    deleted = Jason.decode!(LoopTools.delete(%{"loop_id" => loop_id}, ctx))
    assert deleted["status"] == "deleted"
    assert Jason.decode!(LoopTools.list(%{}, ctx)) == []
  end

  test "a Task round manages only its Task's loop; other rounds only the agent's unbound loops",
       %{ctx: ctx} do
    :ok = put_file!(ctx.agent_id, "/loops/main.elf", <<0x7F, ?E, ?L, ?F>>)
    task_a = in_task(ctx, "cnv_a")
    task_b = in_task(ctx, "cnv_b")
    create = &Jason.decode!(LoopTools.create(%{"path" => "/loops/main.elf"}, &1))
    # A loop Task A's Session made before loops recorded their Task.
    %{"loop_id" => legacy} = create.(Map.put(task_a, :acting, :none))
    %{"loop_id" => a} = create.(task_a)
    %{"loop_id" => b} = create.(task_b)
    %{"loop_id" => free} = create.(ctx)

    assert [%{"loop_id" => ^b, "task_conversation_id" => "cnv_b"}] =
             Jason.decode!(LoopTools.list(%{}, task_b))

    assert [%{"loop_id" => ^legacy}, %{"loop_id" => ^a, "task_conversation_id" => "cnv_a"}] =
             Jason.decode!(LoopTools.list(%{}, task_a))

    assert [%{"loop_id" => ^legacy}, %{"loop_id" => ^free} = listed] =
             Jason.decode!(LoopTools.list(%{}, ctx))

    refute Map.has_key?(listed, "task_conversation_id")

    # Task B's round, and a round outside any Task, cannot reach Task A's loop.
    for caller <- [task_b, ctx],
        call <- [
          &LoopTools.get/2,
          &LoopTools.pause/2,
          &LoopTools.resume/2,
          &LoopTools.delete/2,
          &LoopTools.webhook(Map.put(&1, "action", "revoke"), &2),
          &LoopTools.send_event(Map.put(&1, "topic", "t"), &2)
        ] do
      assert_raise RuntimeError, ~r/loop not found/, fn -> call.(%{"loop_id" => a}, caller) end
    end

    for loop_id <- [free, legacy] do
      assert_raise RuntimeError, ~r/loop not found/, fn ->
        LoopTools.get(%{"loop_id" => loop_id}, task_b)
      end
    end

    # Task A's rounds reach it, also one its loop woke without a Task Message.
    woken = Map.put(task_a, :acting, :none)
    assert %{"paused_by" => "user"} = Jason.decode!(LoopTools.pause(%{"loop_id" => a}, woken))
    assert %{"status" => "active"} = Jason.decode!(LoopTools.resume(%{"loop_id" => a}, task_a))

    # Creating again in Task A gives its one loop a new program.
    assert %{"loop_id" => ^a, "status" => "active"} = create.(task_a)

    assert %{"status" => "deleted"} = Jason.decode!(LoopTools.delete(%{"loop_id" => a}, task_a))
    assert [%{"loop_id" => ^legacy}] = Jason.decode!(LoopTools.list(%{}, task_a))
    assert [%{"loop_id" => ^b}] = Jason.decode!(LoopTools.list(%{}, task_b))
  end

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

  test "another agent's loop is indistinguishable from a missing one", %{ctx: ctx} do
    :ok = put_file!(ctx.agent_id, "/loops/main.elf", <<0x7F, ?E, ?L, ?F>>)
    %{"loop_id" => loop_id} = Jason.decode!(LoopTools.create(%{"path" => "/loops/main.elf"}, ctx))

    other = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(other, %{"role" => "worker"})
    other_ctx = %{agent_id: other, session_id: SalixStore.Ids.new_session_id(), role: "worker"}

    assert_raise RuntimeError, ~r/loop not found/, fn ->
      LoopTools.get(%{"loop_id" => loop_id}, other_ctx)
    end

    assert_raise RuntimeError, ~r/loop not found/, fn ->
      LoopTools.delete(%{"loop_id" => loop_id}, other_ctx)
    end

    assert [_] = Jason.decode!(LoopTools.list(%{}, ctx))
  end

  defmodule AlwaysHostCommand do
    def host_command?(_ctx), do: true
  end

  describe "schema-to-handler drift prevention and HomeWidget binding/security" do
    test "every key in loop.create schema is forwarded through Tools.Loops.create/2 (including read_only: false and target_widget_id)" do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      ws = SalixStore.Ids.new_group_id(tenant_id)
      SalixAgent.TestSupport.create_control_group!(ws, %{"name" => "Loop Schema Contract"})

      worker =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws, %{
          "name" => "SchemaWorker",
          "role" => "worker"
        })

      agent_id = worker["agent_id"]
      session_id = SalixStore.Ids.new_session_id()
      :ok = put_file!(agent_id, "/loops/schema.elf", <<0x7F, ?E, ?L, ?F, 1, 1>>)

      {:ok, [sp]} = HomeSpaces.list(ws)

      task_conv = "cnv1_schema_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      {:ok, w1} =
        HomeWidgets.create(ws, %{
          "space_id" => sp["id"],
          "kind" => "custom_ui",
          "title" => "Schema Bound Card",
          "source_conversation_id" => task_conv
        })

      {:ok, %{"loop_id" => task_loop_id}} =
        SalixAgent.Loops.request_task_loop(%{
          "tenant_id" => tenant_id,
          "group_id" => ws,
          "agent_id" => agent_id,
          "task_conversation_id" => task_conv,
          "trigger" => %{"every_minutes" => 15}
        })

      # No trusted_origins["target_widget_id"] and no owned_by_widget_id on pending loop:
      # proves Tools.Loops.create/2 forwards explicit "target_widget_id" without implicit fallback.
      task_ctx = %{
        agent_id: agent_id,
        session_id: session_id,
        group_id: ws,
        tenant_id: tenant_id,
        role: "worker",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true,
        conversation_id: task_conv,
        task_conversation_id: task_conv
      }

      # 1. Task Loop activation via real Tools.Loops.create/2 forwards target_widget_id, config, name, read_only: false
      created_task =
        Jason.decode!(
          LoopTools.create(
            %{
              "path" => "/loops/schema.elf",
              "name" => "Task Monitor",
              "config" => %{"mode" => "strict"},
              "read_only" => false,
              "target_widget_id" => w1["id"]
            },
            task_ctx
          )
        )

      assert created_task["loop_id"] == task_loop_id
      assert created_task["name"] == "Task Monitor"
      assert created_task["config"]["mode"] == "strict"
      assert created_task["config"]["owned_by_widget_id"] == w1["id"]
      refute created_task["read_only"]

      {:ok, bound_w1} = HomeWidgets.get(ws, w1["id"])
      assert bound_w1["loop_id"] == task_loop_id
      assert bound_w1["source_loop_task_id"] == task_conv

      # Subsequent owns_source update succeeds (no "cannot claim ownership of an independent loop")
      assert {:ok, _} =
               HomeWidgets.update(ws, w1["id"], %{
                 "loop_id" => task_loop_id,
                 "owns_source" => true
               })

      # 2. Standalone loops cover remaining schema keys (every_minutes, cron, timezone)
      free_ctx = %{
        agent_id: agent_id,
        session_id: SalixStore.Ids.new_session_id(),
        group_id: ws,
        tenant_id: tenant_id,
        role: "worker",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true
      }

      by_interval =
        Jason.decode!(
          LoopTools.create(
            %{
              "path" => "/loops/schema.elf",
              "name" => "Interval Loop",
              "every_minutes" => 20,
              "read_only" => true
            },
            free_ctx
          )
        )

      assert by_interval["trigger"] == %{"every_minutes" => 20}
      assert by_interval["read_only"] == true

      # Non-boolean read_only proves read_only is forwarded rather than dropped
      assert_raise RuntimeError, ~r/read_only/, fn ->
        LoopTools.create(%{"path" => "/loops/schema.elf", "read_only" => "nope"}, free_ctx)
      end

      by_cron =
        Jason.decode!(
          LoopTools.create(
            %{
              "path" => "/loops/schema.elf",
              "name" => "Cron Loop",
              "cron" => "0 9 * * *",
              "timezone" => "Asia/Shanghai"
            },
            free_ctx
          )
        )

      assert by_cron["trigger"] == %{"cron" => "0 9 * * *", "timezone" => "Asia/Shanghai"}

      # Contract check: every declared property in create_schema() was exercised above
      declared = MapSet.new(Map.keys(LoopTools.create_schema()["properties"]))

      exercised =
        MapSet.new(~w(path name config every_minutes cron timezone read_only target_widget_id))

      assert declared == exercised

      # Invalid / non-string target_widget_id fails closed
      assert_raise RuntimeError, ~r/invalid target_widget_id/, fn ->
        LoopTools.create(%{"path" => "/loops/schema.elf", "target_widget_id" => 123}, free_ctx)
      end
    end

    test "blocks cross-task card hijack, prompt injection, and restricted collaboration worker target_widget_id" do
      prev_collab_mod = SystemsRuntime.get_env(:salix_agent, :collaboration_command_mod)
      SystemsRuntime.put_env(:salix_agent, :collaboration_command_mod, AlwaysHostCommand)

      on_exit(fn ->
        if prev_collab_mod,
          do: SystemsRuntime.put_env(:salix_agent, :collaboration_command_mod, prev_collab_mod),
          else: SystemsRuntime.delete_env(:salix_agent, :collaboration_command_mod)
      end)

      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      ws = SalixStore.Ids.new_group_id(tenant_id)
      SalixAgent.TestSupport.create_control_group!(ws, %{"name" => "Loop Security"})

      worker =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws, %{
          "name" => "SecWorker",
          "role" => "worker"
        })

      agent_id = worker["agent_id"]
      :ok = put_file!(agent_id, "/loops/sec.elf", <<0x7F, ?E, ?L, ?F, 1, 1>>)

      {:ok, [sp]} = HomeSpaces.list(ws)

      {:ok, w_a} =
        HomeWidgets.create(ws, %{
          "space_id" => sp["id"],
          "kind" => "custom_ui",
          "title" => "Card A"
        })

      {:ok, w_a_other} =
        HomeWidgets.create(ws, %{
          "space_id" => sp["id"],
          "kind" => "custom_ui",
          "title" => "Card A Other"
        })

      {:ok, w_b} =
        HomeWidgets.create(ws, %{
          "space_id" => sp["id"],
          "kind" => "custom_ui",
          "title" => "Card B"
        })

      task_a = "cnv1_sec_a_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      task_b = "cnv1_sec_b_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      {:ok, %{"loop_id" => loop_a_id}} =
        SalixAgent.Loops.request_task_loop(%{
          "tenant_id" => tenant_id,
          "group_id" => ws,
          "agent_id" => agent_id,
          "task_conversation_id" => task_a,
          "trigger" => %{"every_minutes" => 15},
          "target_widget_id" => w_a["id"]
        })

      {:ok, %{"loop_id" => loop_b_id}} =
        SalixAgent.Loops.request_task_loop(%{
          "tenant_id" => tenant_id,
          "group_id" => ws,
          "agent_id" => agent_id,
          "task_conversation_id" => task_b,
          "trigger" => %{"every_minutes" => 15},
          "target_widget_id" => w_b["id"]
        })

      task_a_ctx = %{
        agent_id: agent_id,
        session_id: SalixStore.Ids.new_session_id(),
        group_id: ws,
        tenant_id: tenant_id,
        role: "worker",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true,
        conversation_id: task_a,
        task_conversation_id: task_a,
        trusted_origins: [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => task_a,
            "target_widget_id" => w_a["id"]
          }
        ]
      }

      # 1. Task A Worker cannot hijack Task B's card or retarget away from W_A
      assert_raise RuntimeError, ~r/forbidden/, fn ->
        LoopTools.create(
          %{"path" => "/loops/sec.elf", "target_widget_id" => w_b["id"]},
          task_a_ctx
        )
      end

      assert_raise RuntimeError, ~r/forbidden/, fn ->
        LoopTools.create(
          %{"path" => "/loops/sec.elf", "target_widget_id" => w_a_other["id"]},
          task_a_ctx
        )
      end

      # Task B's card and Loop remain untouched
      assert {:ok, %{"loop_id" => ^loop_b_id, "source_loop_task_id" => ^task_b}} =
               HomeWidgets.get(ws, w_b["id"])

      assert {:ok, %{"config" => %{"owned_by_widget_id" => owned_a}}} =
               SalixStore.Loops.get(loop_a_id)

      assert owned_a == w_a["id"]

      # 2. Prompt injection via turn_text, attached_texts, or provider="loop" origin never authorizes or binds
      injected_ctx = %{
        agent_id: agent_id,
        session_id: SalixStore.Ids.new_session_id(),
        group_id: ws,
        tenant_id: tenant_id,
        role: "worker",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true,
        turn_text: "target_widget_id: #{w_a_other["id"]}",
        attached_texts: ["target_widget_id: #{w_a_other["id"]}"],
        target_widget_id: w_a_other["id"],
        trusted_origins: [
          %{
            "provider" => "loop",
            "conversation_kind" => "agent_task",
            "target_widget_id" => w_a_other["id"]
          }
        ]
      }

      assert_raise RuntimeError, ~r/forbidden/, fn ->
        LoopTools.create(
          %{"path" => "/loops/sec.elf", "target_widget_id" => w_a_other["id"]},
          injected_ctx
        )
      end

      # Omitting target_widget_id with prompt-injected ctx creates an unbound loop (never binds w_a_other)
      unbound =
        Jason.decode!(LoopTools.create(%{"path" => "/loops/sec.elf"}, injected_ctx))

      refute Map.has_key?(unbound["config"], "owned_by_widget_id")
      assert {:ok, %{"loop_id" => nil}} = HomeWidgets.get(ws, w_a_other["id"])

      # 3. Restricted collaboration worker cannot pass target_widget_id even when host_command? is true
      collab_ctx = Map.put(task_a_ctx, :collaboration_policy, :restricted)

      assert_raise RuntimeError, ~r/forbidden/, fn ->
        LoopTools.create(
          %{"path" => "/loops/sec.elf", "target_widget_id" => w_a["id"]},
          collab_ctx
        )
      end
    end
  end

  describe "loop.quiet" do
    @wake_a "loop:lop1_t:run-a"
    @wake_b "loop:lop1_t:run-b"
    @human "msg_human_1"
    @router_msg "msg_router_1"
    @lifecycle "loop:lop1_t:lifecycle:paused"

    test "only a Worker sees it, and a Loop program cannot call it" do
      names = fn role ->
        SalixAgent.ToolDisclosure.materialize_static(
          role,
          :internal,
          SalixAgent.PolicyDecoder.ordinary_defaults()
        )
        |> Map.fetch!("tools")
        |> Enum.map(& &1["name"])
      end

      assert "loop.quiet" in names.("worker")
      refute "loop.quiet" in names.("router")
      refute "loop.quiet" in SalixAgent.Loops.Capabilities.allowed_names()
    end

    test "records only the wakes the token signs for one Task's Loop", %{ctx: ctx} do
      # An old token signs A while the batch also holds a newer wake B: only A
      # is recorded, so B still owes a result.
      quiet_ctx = cmft(ctx, [@wake_a, @wake_b], [@wake_a])

      assert %{"status" => "quiet", "conversation_id" => "cnv_task", "seq" => 7} =
               Jason.decode!(LoopTools.quiet(%{}, quiet_ctx))

      agent_id = ctx.agent_id
      session_id = ctx.session_id

      assert_received {:loop_quiet, %{"group_id" => "grp_t", "conversation_id" => "cnv_task"},
                       ^agent_id, ^session_id, [@wake_a]}

      # A retry after a lost response records again.
      assert %{"seq" => 7} = Jason.decode!(LoopTools.quiet(%{}, quiet_ctx))
      assert_received {:loop_quiet, _loop, _agent, _session, [@wake_a]}

      # A signed internal system nudge in the same Task is forwarded to the Task owner.
      nudge_ctx = cmft(ctx, ["msg_nudge_1"], ["msg_nudge_1"])

      assert %{"status" => "quiet", "conversation_id" => "cnv_task", "seq" => 7} =
               Jason.decode!(LoopTools.quiet(%{}, nudge_ctx))

      assert_received {:loop_quiet, %{"group_id" => "grp_t", "conversation_id" => "cnv_task"},
                       ^agent_id, ^session_id, ["msg_nudge_1"]}
    end

    test "refuses every call that is not only signed run wakes of one Task", %{ctx: ctx} do
      signed = cmft(ctx, [@wake_a], [@wake_a])

      refused = [
        # A cloud round: no signed requester.
        Map.delete(signed, :requester_source_message_ids),
        Map.put(signed, :requester_source_message_ids, []),
        Map.put(signed, :role, "router"),
        Map.put(signed, :source_message_ids_truncated, true),
        cmft(ctx, [@human, @wake_b], [@wake_b]),
        cmft(ctx, [@wake_a, @human], [@wake_a]),
        cmft(ctx, [@router_msg], [@router_msg]),
        cmft(ctx, [@wake_a, @router_msg], [@wake_a]),
        cmft(ctx, [@router_msg, @wake_b], [@wake_b]),
        cmft(ctx, [@wake_a, @lifecycle], [@wake_a]),
        cmft(ctx, [@lifecycle], [@lifecycle]),
        # A reminder's token with an old wake in `_meta`.
        cmft(ctx, [@wake_a], ["msg_nudge"]),
        # An id without an origin, or not admitted to the Session.
        Map.update!(
          cmft(ctx, [@wake_a, @wake_b], [@wake_a]),
          :trusted_origins,
          &Enum.take(&1, 1)
        ),
        Map.put(cmft(ctx, [@wake_a, @wake_b], [@wake_a]), :admitted_source_message_ids, [@wake_a])
      ]

      for quiet_ctx <- refused do
        assert_raise RuntimeError, ~r/cannot end quietly/, fn ->
          LoopTools.quiet(%{}, quiet_ctx)
        end
      end

      refute_received {:loop_quiet, _, _, _, _}

      Process.put(:loop_quiet_reply, {:error, :not_quiet})
      assert_raise RuntimeError, ~r/cannot end quietly/, fn -> LoopTools.quiet(%{}, signed) end

      Process.put(:loop_quiet_reply, {:error, :timeout})
      assert_raise RuntimeError, ~r/retry loop.quiet/, fn -> LoopTools.quiet(%{}, signed) end
    end

    defp cmft(ctx, source_ids, signed) do
      origin = fn
        "loop:" <> _ ->
          %{
            "provider" => "loop",
            "conversation_kind" => "agent_task",
            "conversation_id" => "cnv_task",
            "agent_group_id" => "grp_t"
          }

        "msg_nudge" <> _ ->
          %{
            "provider" => "internal",
            "source_actor_type" => "system",
            "conversation_kind" => "agent_task",
            "conversation_id" => "cnv_task",
            "agent_group_id" => "grp_t"
          }

        "msg_router" <> _ ->
          %{
            "provider" => "internal",
            "source_actor_type" => "agent",
            "conversation_kind" => "agent_task",
            "conversation_id" => "cnv_task",
            "agent_group_id" => "grp_t"
          }

        _person ->
          %{
            "provider" => "internal",
            "source_actor_type" => "user",
            "conversation_kind" => "agent_task",
            "conversation_id" => "cnv_task",
            "agent_group_id" => "grp_t"
          }
      end

      Map.merge(ctx, %{
        source_message_ids: source_ids,
        trusted_origins: Enum.map(source_ids, origin),
        admitted_source_message_ids: source_ids,
        requester_source_message_ids: signed
      })
    end
  end
end
