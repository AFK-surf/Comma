defmodule SalixAgent.ToolsSchedulesTest do
  @moduledoc """
  Real tool-entry tests for `SalixAgent.Tools.Schedules` + `SalixCluster.Schedules`
  + `SalixStore.HomeWidgets` single-transaction widget binding, dedupe safety,
  explicit-only binding, and authorization boundaries.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.Schedules, as: ScheduleTool
  alias SalixStore.{HomeSpaces, HomeWidgets, Repo, Schedules}

  setup do
    prev_mod = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, SalixCluster.Schedules)

    on_exit(fn ->
      if prev_mod,
        do: SystemsRuntime.put_env(:salix_agent, :schedules_mod, prev_mod),
        else: SystemsRuntime.delete_env(:salix_agent, :schedules_mod)
    end)

    ws = "grp1_tsched_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    agent_id =
      "agt1_tsched_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    session_id = SalixStore.Ids.new_session_id()
    :ok = HomeSpaces.ensure_default_space(ws)
    {:ok, [sp]} = HomeSpaces.list(ws)

    Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision)
      VALUES ($1, $2, $3, $4, 1, ''::bytea, 'owner', 1, 1)
      ON CONFLICT (agent_id) DO NOTHING
      """,
      [agent_id, "ten1_tsched", ws, "router"]
    )

    router_ctx = %{
      agent_id: agent_id,
      session_id: session_id,
      group_id: ws,
      tenant_id: "ten1_tsched",
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true
    }

    {:ok, ws: ws, sp: sp, agent_id: agent_id, session_id: session_id, router_ctx: router_ctx}
  end

  defp count_agent_schedules(agent_id) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM schedules WHERE agent_id = $1", [agent_id])

    count
  end

  test "reply-card turn omitting target_widget_id creates an independent reminder untouched by widget delete",
       %{ws: ws, sp: sp, router_ctx: router_ctx} do
    {:ok, widget} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Daily Digest Card"
      })

    # Even with widget reply context present on ctx, schedule.create NEVER implicitly binds
    reply_ctx =
      router_ctx
      |> Map.put(:target_widget_id, widget["id"])
      |> Map.put(:target_widget_ids, [widget["id"]])
      |> Map.put(:attached_texts, ["target_widget_id: #{widget["id"]}"])

    created =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{"prompt" => "Remind me to check status", "interval_minutes" => 30},
          reply_ctx
        )
      )

    sched_id = created["id"]
    refute Map.has_key?(created, "owned_by_widget_id")

    assert {:ok, %{"schedule_id" => nil}} = HomeWidgets.get(ws, widget["id"])

    # Deleting the card leaves the independent reminder active
    assert {:ok, _meta} = HomeWidgets.delete_with_meta(ws, widget["id"])
    assert {:ok, %{"status" => "active"}} = Schedules.get(sched_id)
  end

  test "rejects non-string target_widget_id, run_at, own_work, restricted policy, and unauthorized worker",
       %{ws: ws, sp: sp, agent_id: agent_id, router_ctx: router_ctx} do
    {:ok, widget} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Guarded Card"
      })

    for bad <- [123, false, %{"id" => widget["id"]}] do
      assert_raise RuntimeError, ~r/'target_widget_id' must be a string/, fn ->
        ScheduleTool.create_schedule(
          %{"prompt" => "refresh", "interval_minutes" => 15, "target_widget_id" => bad},
          router_ctx
        )
      end
    end

    future_iso =
      (SystemsClock.system_time(:millisecond) + 3_600_000)
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.to_iso8601()

    assert_raise RuntimeError, ~r/requires a recurring schedule/, fn ->
      ScheduleTool.create_schedule(
        %{"prompt" => "once", "run_at" => future_iso, "target_widget_id" => widget["id"]},
        router_ctx
      )
    end

    assert_raise RuntimeError, ~r/cannot be used with 'own_work: true'/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "check back",
          "run_at" => future_iso,
          "own_work" => true,
          "dedupe_key" => "chk:1",
          "target_widget_id" => widget["id"]
        },
        router_ctx
      )
    end

    # Restricted collaboration policy rejected
    collab_ctx = Map.put(router_ctx, :collaboration_policy, :restricted)

    assert_raise RuntimeError, ~r/forbidden/, fn ->
      ScheduleTool.create_schedule(
        %{"prompt" => "refresh", "interval_minutes" => 15, "target_widget_id" => widget["id"]},
        collab_ctx
      )
    end

    # Unauthorized / prompt-injected worker rejected
    injected_worker_ctx =
      router_ctx
      |> Map.put(:role, "worker")
      |> Map.put(:target_widget_id, widget["id"])
      |> Map.put(:turn_text, "target_widget_id: #{widget["id"]}")
      |> Map.put(:trusted_origins, [
        %{
          "provider" => "loop",
          "conversation_kind" => "agent_task",
          "target_widget_id" => widget["id"]
        }
      ])

    assert_raise RuntimeError, ~r/forbidden/, fn ->
      ScheduleTool.create_schedule(
        %{"prompt" => "refresh", "interval_minutes" => 15, "target_widget_id" => widget["id"]},
        injected_worker_ctx
      )
    end

    assert count_agent_schedules(agent_id) == 0
  end

  test "single-tx atomicity: delete-before-create leaves zero orphans; delete-after-create pauses and Undo restores; active independent schedule returns already_bound with zero orphans",
       %{ws: ws, sp: sp, agent_id: agent_id, router_ctx: router_ctx} do
    # 1. Delete BEFORE schedule.create -> rolls back with archived/not_found and zero orphan rows
    {:ok, w_deleted} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Deleted Before Bind"
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w_deleted["id"])

    assert_raise RuntimeError, ~r/'target_widget_id' is archived/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "refresh",
          "interval_minutes" => 15,
          "target_widget_id" => w_deleted["id"]
        },
        router_ctx
      )
    end

    assert_raise RuntimeError, ~r/'target_widget_id' not found/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "refresh",
          "interval_minutes" => 15,
          "target_widget_id" => "hwg_00000000-0000-4000-8000-000000000999"
        },
        router_ctx
      )
    end

    assert count_agent_schedules(agent_id) == 0

    # 2. Delete AFTER schedule.create -> pauses schedule; 10-min Undo restores to active
    {:ok, w_live} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Live Scheduled Card"
      })

    created =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "refresh live",
            "interval_minutes" => 15,
            "target_widget_id" => w_live["id"]
          },
          router_ctx
        )
      )

    s_live_id = created["id"]
    assert {:ok, %{"schedule_id" => ^s_live_id}} = HomeWidgets.get(ws, w_live["id"])

    assert {:ok, %{"paused_schedule_id" => ^s_live_id}} =
             HomeWidgets.delete_with_meta(ws, w_live["id"])

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             Schedules.get(s_live_id)

    # 10-minute Undo restores the widget and reactivates its schedule
    assert {:ok, restored} =
             HomeWidgets.create(ws, %{
               "id" => w_live["id"],
               "space_id" => sp["id"],
               "kind" => "custom_ui",
               "title" => "Live Scheduled Card",
               "schedule_id" => s_live_id
             })

    assert restored["schedule_id"] == s_live_id
    assert {:ok, %{"status" => "active"}} = Schedules.get(s_live_id)

    # 3. Card already bound to an active independent schedule -> rejected with zero orphan rows
    indep_id =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{"prompt" => "independent", "interval_minutes" => 60},
          router_ctx
        )
      )["id"]

    {:ok, w_indep} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Independent Schedule Card",
        "schedule_id" => indep_id
      })

    before_count = count_agent_schedules(agent_id)

    assert_raise RuntimeError, ~r/already bound to an active schedule/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "hijack attempt",
          "interval_minutes" => 10,
          "target_widget_id" => w_indep["id"]
        },
        router_ctx
      )
    end

    assert count_agent_schedules(agent_id) == before_count
    assert {:ok, %{"schedule_id" => ^indep_id}} = HomeWidgets.get(ws, w_indep["id"])
  end

  test "dedupe safety: S1 -> S2 -> replay S1 raises conflict without reverting S2; replay S1 after soft-delete never deletes S1 and Undo still restores S1",
       %{ws: ws, sp: sp, router_ctx: router_ctx} do
    # Part A: S1 -> S2 -> replay S1
    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Dedupe Replace Card"
      })

    s1 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "v1",
            "interval_minutes" => 15,
            "dedupe_key" => "w1:s1",
            "target_widget_id" => w1["id"]
          },
          router_ctx
        )
      )

    s1_id = s1["id"]
    assert {:ok, %{"schedule_id" => ^s1_id}} = HomeWidgets.get(ws, w1["id"])

    # Same dedupe_key while still bound to S1 deduplicates cleanly
    s1_dup =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "v1",
            "interval_minutes" => 15,
            "dedupe_key" => "w1:s1",
            "target_widget_id" => w1["id"]
          },
          router_ctx
        )
      )

    assert s1_dup["id"] == s1_id
    assert s1_dup["deduplicated"] == true

    # Replace W1's owned schedule S1 -> S2: without replace_schedule_id is rejected; with replace_schedule_id succeeds
    # (with a second card in another space sharing S1 so S1 stays alive in DB!)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Shared Sched Space"})

    {:ok, w1_sharer} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Sharer keeping S1 alive",
        "schedule_id" => s1_id
      })

    assert w1_sharer["id"] != w1["id"]

    assert_raise RuntimeError, ~r/already bound to an active schedule/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "v2",
          "interval_minutes" => 30,
          "dedupe_key" => "w1:s2",
          "target_widget_id" => w1["id"]
        },
        router_ctx
      )
    end

    {:ok, w1_before_s2} = HomeWidgets.get(ws, w1["id"])

    s2 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "v2",
            "interval_minutes" => 30,
            "dedupe_key" => "w1:s2",
            "target_widget_id" => w1["id"],
            "replace_schedule_id" => s1_id,
            "expected_revision" => w1_before_s2["revision"]
          },
          router_ctx
        )
      )

    s2_id = s2["id"]
    assert s2_id != s1_id
    assert {:ok, %{"schedule_id" => ^s2_id}} = HomeWidgets.get(ws, w1["id"])

    # S1 was NOT deleted because w1_sharer still references it, and ownership transferred to w1_sharer!
    sharer_id = w1_sharer["id"]

    assert {:ok, %{"status" => "active", "owned_by_widget_id" => ^sharer_id}} =
             Schedules.get(s1_id)

    # Same dedupe_key with different spec parameters raises conflict
    assert_raise RuntimeError, ~r/different schedule parameters/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "v2 altered",
          "interval_minutes" => 45,
          "dedupe_key" => "w1:s2",
          "target_widget_id" => w1["id"]
        },
        router_ctx
      )
    end

    # Replaying S1's dedupe_key against W1 MUST fail conflict (ownership transferred to w1_sharer) and NEVER revert W1 back to S1
    assert_raise RuntimeError, ~r/belongs to a different widget/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "v1",
          "interval_minutes" => 15,
          "dedupe_key" => "w1:s1",
          "target_widget_id" => w1["id"]
        },
        router_ctx
      )
    end

    assert {:ok, %{"schedule_id" => ^s2_id}} = HomeWidgets.get(ws, w1["id"])

    # Because S1 ownership transferred to w1_sharer, w1_sharer can now replace S1 -> S3 and delete unreferenced S1
    {:ok, sharer_before_s3} = HomeWidgets.get(ws, sharer_id)

    s3_id =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "sharer v3",
            "interval_minutes" => 45,
            "dedupe_key" => "sharer:s3",
            "target_widget_id" => sharer_id,
            "replace_schedule_id" => s1_id,
            "expected_revision" => sharer_before_s3["revision"]
          },
          router_ctx
        )
      )["id"]

    assert s3_id != s1_id
    assert {:ok, %{"schedule_id" => ^s3_id}} = HomeWidgets.get(ws, sharer_id)
    assert {:error, :not_found} = Schedules.get(s1_id)

    # Untargeted schedule.create colliding on a widget-owned dedupe_key raises conflict
    assert_raise RuntimeError, ~r/widget-owned schedule/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "v2",
          "interval_minutes" => 30,
          "dedupe_key" => "w1:s2"
        },
        router_ctx
      )
    end

    # Part A2 (Single-card, NO sharer): S1 -> S2 deletes S1, then replaying S1 MUST NOT delete S2 or revert W_single
    {:ok, w_single} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Single Card Replay Guard"
      })

    single_s1_id =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "single v1",
            "interval_minutes" => 15,
            "dedupe_key" => "single:s1",
            "target_widget_id" => w_single["id"]
          },
          router_ctx
        )
      )["id"]

    # Without explicit replace_schedule_id, creating S2 is rejected
    assert_raise RuntimeError, ~r/already bound to an active schedule/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "single v2",
          "interval_minutes" => 30,
          "dedupe_key" => "single:s2",
          "target_widget_id" => w_single["id"]
        },
        router_ctx
      )
    end

    # Explicit replace_schedule_id without expected_revision is rejected
    assert_raise RuntimeError,
                 ~r/'expected_revision' is required when 'replace_schedule_id' is set/,
                 fn ->
                   ScheduleTool.create_schedule(
                     %{
                       "prompt" => "single v2",
                       "interval_minutes" => 30,
                       "dedupe_key" => "single:s2",
                       "target_widget_id" => w_single["id"],
                       "replace_schedule_id" => single_s1_id
                     },
                     router_ctx
                   )
                 end

    # Explicit replace_schedule_id + expected_revision swaps S1 -> S2 and deletes unreferenced S1
    {:ok, w_single_rev1} = HomeWidgets.get(ws, w_single["id"])
    rev1 = w_single_rev1["revision"]

    single_s2_id =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "single v2",
            "interval_minutes" => 30,
            "dedupe_key" => "single:s2",
            "target_widget_id" => w_single["id"],
            "replace_schedule_id" => single_s1_id,
            "expected_revision" => rev1
          },
          router_ctx
        )
      )["id"]

    assert single_s2_id != single_s1_id
    assert {:error, :not_found} = Schedules.get(single_s1_id)
    {:ok, w_single_rev2} = HomeWidgets.get(ws, w_single["id"])
    assert w_single_rev2["schedule_id"] == single_s2_id
    rev2 = w_single_rev2["revision"]
    assert rev2 > rev1

    # Lost-receipt retry of S2 with its ORIGINAL expected_revision (rev1) hits read-only dedupe cleanly!
    single_s2_retry =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "single v2",
            "interval_minutes" => 30,
            "dedupe_key" => "single:s2",
            "target_widget_id" => w_single["id"],
            "replace_schedule_id" => single_s1_id,
            "expected_revision" => rev1
          },
          router_ctx
        )
      )

    assert single_s2_retry["deduplicated"] == true
    assert single_s2_retry["id"] == single_s2_id
    assert {:ok, %{"status" => "active"}} = Schedules.get(single_s2_id)

    # Replaying S1 (without or with stale replace_schedule_id) MUST fail and keep S2 alive!
    assert_raise RuntimeError, ~r/already bound to an active schedule/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "single v1",
          "interval_minutes" => 15,
          "dedupe_key" => "single:s1",
          "target_widget_id" => w_single["id"]
        },
        router_ctx
      )
    end

    assert_raise RuntimeError, ~r/replace conflict/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "single v1",
          "interval_minutes" => 15,
          "dedupe_key" => "single:s1",
          "target_widget_id" => w_single["id"],
          "replace_schedule_id" => single_s1_id,
          "expected_revision" => rev2
        },
        router_ctx
      )
    end

    assert {:ok, %{"status" => "active"}} = Schedules.get(single_s2_id)
    assert {:ok, %{"schedule_id" => ^single_s2_id}} = HomeWidgets.get(ws, w_single["id"])

    # Continue S2 -> S1' (reusing single:s1 dedupe_key at rev2 -> rev3); delayed replay of old S2
    # (replace_schedule_id: S1, expected_revision: rev1) MUST be rejected by :stale_widget_revision and keep S1' alive!
    single_s1_prime_id =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "single v1 recreated",
            "interval_minutes" => 15,
            "dedupe_key" => "single:s1",
            "target_widget_id" => w_single["id"],
            "replace_schedule_id" => single_s2_id,
            "expected_revision" => rev2
          },
          router_ctx
        )
      )["id"]

    assert single_s1_prime_id == single_s1_id
    assert {:error, :not_found} = Schedules.get(single_s2_id)
    assert {:ok, %{"schedule_id" => ^single_s1_prime_id}} = HomeWidgets.get(ws, w_single["id"])

    assert_raise RuntimeError, ~r/revision is stale/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "single v2",
          "interval_minutes" => 30,
          "dedupe_key" => "single:s2",
          "target_widget_id" => w_single["id"],
          "replace_schedule_id" => single_s1_id,
          "expected_revision" => rev1
        },
        router_ctx
      )
    end

    assert {:ok, %{"status" => "active"}} = Schedules.get(single_s1_prime_id)
    assert {:ok, %{"schedule_id" => ^single_s1_prime_id}} = HomeWidgets.get(ws, w_single["id"])

    # Cross-source conflict: card bound to an active Loop rejects schedule.create(target_widget_id)
    now = SystemsClock.system_time(:millisecond)
    active_loop_id = "lop1_xsrc_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => active_loop_id,
        "tenant_id" => "ten1_tsched",
        "group_id" => ws,
        "agent_id" => router_ctx.agent_id,
        "session_id" => router_ctx.session_id,
        "name" => "Active Loop",
        "trigger" => %{"every_minutes" => 15},
        "status" => "active",
        "config" => %{},
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, w_loop} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Loop Bound Card",
        "loop_id" => active_loop_id
      })

    assert_raise RuntimeError, ~r/already bound to an active schedule or loop/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "conflicting schedule",
          "interval_minutes" => 15,
          "target_widget_id" => w_loop["id"]
        },
        router_ctx
      )
    end

    assert {:ok, %{"loop_id" => ^active_loop_id, "schedule_id" => nil}} =
             HomeWidgets.get(ws, w_loop["id"])

    # Part B: Soft-delete card bound to S_arch, then replay S_arch -> archived error, S_arch NOT deleted, Undo restores S_arch
    {:ok, w_arch} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Soft Delete Dedupe Card"
      })

    s_arch =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "arch monitor",
            "interval_minutes" => 20,
            "dedupe_key" => "w_arch:s1",
            "target_widget_id" => w_arch["id"]
          },
          router_ctx
        )
      )

    s_arch_id = s_arch["id"]

    assert {:ok, %{"paused_schedule_id" => ^s_arch_id}} =
             HomeWidgets.delete_with_meta(ws, w_arch["id"])

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             Schedules.get(s_arch_id)

    # Replay after soft-delete raises archived and NEVER deletes S_arch
    assert_raise RuntimeError, ~r/'target_widget_id' is archived/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "arch monitor",
          "interval_minutes" => 20,
          "dedupe_key" => "w_arch:s1",
          "target_widget_id" => w_arch["id"]
        },
        router_ctx
      )
    end

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             Schedules.get(s_arch_id)

    # Undo restores w_arch and reactivates S_arch cleanly
    assert {:ok, _restored} =
             HomeWidgets.create(ws, %{
               "id" => w_arch["id"],
               "space_id" => sp["id"],
               "kind" => "custom_ui",
               "title" => "Soft Delete Dedupe Card",
               "schedule_id" => s_arch_id
             })

    assert {:ok, %{"status" => "active"}} = Schedules.get(s_arch_id)
  end

  test "worker schedule.list and schedule.delete are strictly isolated by (agent_id, session_id)",
       %{ws: ws} do
    worker_id =
      "agt1_wsched_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision)
      VALUES ($1, 'ten1_tsched', $2, 'worker', 1, ''::bytea, 'owner', 1, 1)
      ON CONFLICT (agent_id) DO NOTHING
      """,
      [worker_id, ws]
    )

    ses_a = SalixStore.Ids.new_session_id()
    ses_b = SalixStore.Ids.new_session_id()

    ctx_a = %{
      agent_id: worker_id,
      session_id: ses_a,
      group_id: ws,
      tenant_id: "ten1_tsched",
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true
    }

    ctx_b = %{ctx_a | session_id: ses_b}

    sched_a =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{"prompt" => "task A schedule", "interval_minutes" => 15},
          ctx_a
        )
      )["id"]

    sched_b =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{"prompt" => "task B schedule", "interval_minutes" => 30},
          ctx_b
        )
      )["id"]

    list_a = Jason.decode!(ScheduleTool.list_schedules(%{}, ctx_a))
    list_b = Jason.decode!(ScheduleTool.list_schedules(%{}, ctx_b))

    assert Enum.map(list_a, & &1["id"]) == [sched_a]
    assert Enum.map(list_b, & &1["id"]) == [sched_b]

    # Worker A cannot delete Worker B's schedule on the same agent_id
    assert_raise RuntimeError, ~r/schedule not found/, fn ->
      ScheduleTool.delete_schedule(%{"schedule_id" => sched_b}, ctx_a)
    end

    assert {:ok, %{"status" => "active"}} = Schedules.get(sched_b)

    # Worker A can delete its own schedule
    assert %{"status" => "deleted", "schedule_id" => ^sched_a} =
             Jason.decode!(ScheduleTool.delete_schedule(%{"schedule_id" => sched_a}, ctx_a))

    assert {:error, :not_found} = Schedules.get(sched_a)
  end

  test "read-only dedupe never revives widget_archived schedule, paused schedule enforces replace_schedule_id & cross-source exclusion, untargeted dedupe checks spec, and schedule takeover clears ended loop_id",
       %{ws: ws, sp: sp, router_ctx: router_ctx} do
    # 1. Detach S_arch via HomeWidgets.update(schedule_id: nil) -> paused_by: widget_archived;
    #    replaying S_arch's dedupe_key MUST fail conflict and NEVER revive S_arch.
    {:ok, w_ro} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Read-Only Dedupe Card"
      })

    s_ro =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "ro monitor",
            "interval_minutes" => 20,
            "dedupe_key" => "ro:s1",
            "target_widget_id" => w_ro["id"]
          },
          router_ctx
        )
      )

    s_ro_id = s_ro["id"]
    {:ok, _} = HomeWidgets.update(ws, w_ro["id"], %{"schedule_id" => nil})

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             Schedules.get(s_ro_id)

    assert_raise RuntimeError, ~r/schedule dedupe conflict/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "ro monitor",
          "interval_minutes" => 20,
          "dedupe_key" => "ro:s1",
          "target_widget_id" => w_ro["id"]
        },
        router_ctx
      )
    end

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             Schedules.get(s_ro_id)

    assert {:ok, %{"schedule_id" => nil}} = HomeWidgets.get(ws, w_ro["id"])

    # 2. Paused schedule on widget counts as live occupancy: blocks new schedule without replace_schedule_id,
    #    blocks cross-source Loop binding, and allows replacement with explicit replace_schedule_id.
    {:ok, w_paused} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Paused Schedule Card"
      })

    s_p1 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "paused sched 1",
            "interval_minutes" => 15,
            "dedupe_key" => "paused:s1",
            "target_widget_id" => w_paused["id"]
          },
          router_ctx
        )
      )

    s_p1_id = s_p1["id"]
    assert {:ok, _} = SalixCluster.Schedules.update(s_p1_id, %{"status" => "paused"})

    assert_raise RuntimeError, ~r/already bound/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "paused sched 2",
          "interval_minutes" => 30,
          "dedupe_key" => "paused:s2",
          "target_widget_id" => w_paused["id"]
        },
        router_ctx
      )
    end

    assert {:error, :already_bound} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => "ten1_tsched",
               "group_id" => ws,
               "agent_id" => router_ctx.agent_id,
               "task_conversation_id" =>
                 "cnv1_paused_sched_#{SystemsRuntime.Proc.unique_integer([:positive])}",
               "trigger" => %{"every_minutes" => 15},
               "target_widget_id" => w_paused["id"]
             })

    {:ok, w_paused_before} = HomeWidgets.get(ws, w_paused["id"])

    s_p2 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "paused sched 2",
            "interval_minutes" => 30,
            "dedupe_key" => "paused:s2",
            "target_widget_id" => w_paused["id"],
            "replace_schedule_id" => s_p1_id,
            "expected_revision" => w_paused_before["revision"]
          },
          router_ctx
        )
      )

    s_p2_id = s_p2["id"]
    assert {:ok, %{"schedule_id" => ^s_p2_id}} = HomeWidgets.get(ws, w_paused["id"])
    assert {:error, :not_found} = Schedules.get(s_p1_id)

    # 3. Untargeted dedupe collision checks spec parameters
    _ =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "standalone reminder A",
            "interval_minutes" => 15,
            "dedupe_key" => "untargeted:spec:1"
          },
          router_ctx
        )
      )

    assert_raise RuntimeError, ~r/schedule dedupe conflict/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "standalone reminder DIFFERENT",
          "interval_minutes" => 15,
          "dedupe_key" => "untargeted:spec:1"
        },
        router_ctx
      )
    end

    # 4. Schedule taking over a widget bound to an ended Loop atomically clears old loop_id & matching source_conversation_id
    now = SystemsClock.system_time(:millisecond)
    ended_lid = "lop1_ended_to_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    ended_conv = "cnv1_ended_to_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => ended_lid,
        "tenant_id" => "ten1_tsched",
        "group_id" => ws,
        "agent_id" => router_ctx.agent_id,
        "session_id" => router_ctx.session_id,
        "task_conversation_id" => ended_conv,
        "name" => "Ended Loop",
        "trigger" => %{"every_minutes" => 15},
        "status" => "ended",
        "ended_at" => now - 1_000,
        "ended_reason" => "max_runs",
        "config" => %{},
        "created_at" => now - 5_000,
        "updated_at" => now - 1_000
      })

    {:ok, w_takeover} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Ended Loop Takeover",
        "loop_id" => ended_lid,
        "source_conversation_id" => ended_conv
      })

    s_takeover =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "takeover monitor",
            "interval_minutes" => 15,
            "target_widget_id" => w_takeover["id"]
          },
          router_ctx
        )
      )

    s_takeover_id = s_takeover["id"]

    assert {:ok,
            %{
              "schedule_id" => ^s_takeover_id,
              "loop_id" => nil,
              "source_conversation_id" => nil
            }} = HomeWidgets.get(ws, w_takeover["id"])
  end

  test "one-shot run_at dedupe keeps silent checkback compatibility; strict replace_schedule_id and expected_revision fence schedule.create",
       %{ws: ws} do
    {:ok, [sp]} = HomeSpaces.list(ws)

    router_ctx = %{
      agent_id: "agt1_r5_sched",
      session_id: SalixStore.Ids.new_session_id(),
      group_id: ws,
      role: "router",
      home_spaces_enabled: true,
      collaboration_policy: :ordinary,
      guest_policy: :ordinary
    }

    # 1. One-shot run_at schedules with the same dedupe_key but different run_at and prompt still deduplicate (silent checkback)
    first_checkback =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "Check back on thread A (attempt 1)",
            "run_at" => "2027-07-20T09:50:00+08:00",
            "dedupe_key" => "checkback:ch1:ts1",
            "own_work" => true
          },
          router_ctx
        )
      )

    second_checkback =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "Check back on thread A (recomputed prompt)",
            "run_at" => "2027-07-20T10:05:00+08:00",
            "dedupe_key" => "checkback:ch1:ts1",
            "own_work" => true
          },
          router_ctx
        )
      )

    assert second_checkback["deduplicated"] == true
    assert second_checkback["id"] == first_checkback["id"]

    {:ok, all_checkbacks} = Schedules.list_by_agents([router_ctx.agent_id])
    assert Enum.count(all_checkbacks, &(&1["id"] == first_checkback["id"])) == 1

    # 1b. Non-own_work one-shot run_at reminder with same dedupe_key but different run_at or prompt MUST raise conflict
    _first_reminder =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "Remind team about release",
            "run_at" => "2027-07-21T09:00:00+08:00",
            "dedupe_key" => "reminder:release:1"
          },
          router_ctx
        )
      )

    assert_raise RuntimeError, ~r/schedule dedupe conflict/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "Remind team about release",
          "run_at" => "2027-07-21T10:00:00+08:00",
          "dedupe_key" => "reminder:release:1"
        },
        router_ctx
      )
    end

    assert_raise RuntimeError, ~r/schedule dedupe conflict/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "Different reminder prompt",
          "run_at" => "2027-07-21T09:00:00+08:00",
          "dedupe_key" => "reminder:release:1"
        },
        router_ctx
      )
    end

    # 2. Empty widget slot + non-empty replace_schedule_id MUST reject with replace conflict
    {:ok, w_empty} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Empty Slot Replace Guard"
      })

    assert_raise RuntimeError, ~r/replace conflict/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "should not bind on empty slot",
          "interval_minutes" => 15,
          "target_widget_id" => w_empty["id"],
          "replace_schedule_id" => "sch1_000000000000000001",
          "expected_revision" => w_empty["revision"]
        },
        router_ctx
      )
    end

    assert {:ok, %{"schedule_id" => nil}} = HomeWidgets.get(ws, w_empty["id"])

    # 3. expected_revision fences stale bind/replace on router and auto-fences worker
    stale_rev = w_empty["revision"] + 99

    assert_raise RuntimeError, ~r/revision is stale/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "stale revision bind",
          "interval_minutes" => 15,
          "target_widget_id" => w_empty["id"],
          "expected_revision" => stale_rev
        },
        router_ctx
      )
    end

    assert {:ok, %{"schedule_id" => nil}} = HomeWidgets.get(ws, w_empty["id"])

    bound_s1 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "matching revision bind",
            "interval_minutes" => 15,
            "target_widget_id" => w_empty["id"],
            "expected_revision" => w_empty["revision"]
          },
          router_ctx
        )
      )

    {:ok, w_after_s1} = HomeWidgets.get(ws, w_empty["id"])
    assert w_after_s1["schedule_id"] == bound_s1["id"]

    # Worker explicit wrong expected_revision is rejected before touching DB, while matching succeeds
    worker_task = "cnv1_r5_sched_w"

    {:ok, w_worker_card} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Worker Revision Fence Card",
        "source_conversation_id" => worker_task
      })

    worker_ctx = %{
      agent_id: "agt1_r5_worker_sched",
      session_id: SalixStore.Ids.new_session_id(),
      group_id: ws,
      role: "worker",
      conversation_id: worker_task,
      task_conversation_id: worker_task,
      home_spaces_enabled: true,
      collaboration_policy: :ordinary,
      guest_policy: :ordinary
    }

    assert_raise RuntimeError, ~r/revision is stale/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "worker wrong rev",
          "interval_minutes" => 15,
          "target_widget_id" => w_worker_card["id"],
          "expected_revision" => w_worker_card["revision"] + 1
        },
        worker_ctx
      )
    end

    worker_s1 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "worker auto-fenced bind",
            "interval_minutes" => 15,
            "target_widget_id" => w_worker_card["id"]
          },
          worker_ctx
        )
      )

    assert {:ok, %{"schedule_id" => worker_s1_id}} = HomeWidgets.get(ws, w_worker_card["id"])
    assert worker_s1_id == worker_s1["id"]

    # 4. Worker authorized ONLY via owning S1 at revision r cannot guess r+1 to race concurrent unbind,
    #    while lost-receipt replay of a succeeded replace with old expected_revision (r < r+1) still deduplicates.
    worker_s1_owner_ctx = %{
      worker_ctx
      | conversation_id: "cnv1_r7_unrelated_conv",
        task_conversation_id: "cnv1_r7_unrelated_conv"
    }

    {:ok, w_before_guess} = HomeWidgets.get(ws, w_worker_card["id"])
    rev_r = w_before_guess["revision"]

    # Guessing expected_revision: r+1 without replace_schedule_id is rejected immediately (raw > auth_rev)
    assert_raise RuntimeError, ~r/revision is stale/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "guessed future rev",
          "interval_minutes" => 20,
          "target_widget_id" => w_worker_card["id"],
          "expected_revision" => rev_r + 1
        },
        worker_s1_owner_ctx
      )
    end

    assert {:ok, %{"schedule_id" => ^worker_s1_id, "revision" => ^rev_r}} =
             HomeWidgets.get(ws, w_worker_card["id"])

    # Succeeding replace S1 -> S2 bumps revision to r2; replaying S2 with original rev_r (< r2) still hits read-only dedupe
    worker_s2 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "worker replaced s2",
            "interval_minutes" => 30,
            "dedupe_key" => "worker:replace:s2",
            "target_widget_id" => w_worker_card["id"],
            "replace_schedule_id" => worker_s1_id,
            "expected_revision" => rev_r
          },
          worker_s1_owner_ctx
        )
      )

    worker_s2_id = worker_s2["id"]
    {:ok, w_after_s2} = HomeWidgets.get(ws, w_worker_card["id"])
    assert w_after_s2["schedule_id"] == worker_s2_id
    assert w_after_s2["revision"] > rev_r

    replay_s2 =
      Jason.decode!(
        ScheduleTool.create_schedule(
          %{
            "prompt" => "worker replaced s2",
            "interval_minutes" => 30,
            "dedupe_key" => "worker:replace:s2",
            "target_widget_id" => w_worker_card["id"],
            "replace_schedule_id" => worker_s1_id,
            "expected_revision" => rev_r
          },
          worker_s1_owner_ctx
        )
      )

    assert replay_s2["deduplicated"] == true
    assert replay_s2["id"] == worker_s2_id

    # Falsifiable raw > auth_rev guard check: replaying the exact same dedupe_key & spec of S2
    # with expected_revision = current_rev + 1 MUST raise stale revision BEFORE reaching bind_new_schedule
    # (otherwise bind_new_schedule's read-only dedupe would return deduplicated: true).
    assert_raise RuntimeError, ~r/revision is stale/, fn ->
      ScheduleTool.create_schedule(
        %{
          "prompt" => "worker replaced s2",
          "interval_minutes" => 30,
          "dedupe_key" => "worker:replace:s2",
          "target_widget_id" => w_worker_card["id"],
          "replace_schedule_id" => worker_s1_id,
          "expected_revision" => w_after_s2["revision"] + 1
        },
        worker_s1_owner_ctx
      )
    end
  end
end
