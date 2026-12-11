defmodule SalixAgent.ProactiveFileDecideTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{Decide, DecideFixture, DependencyJob}
  alias SalixAgent.Decide.Limits

  setup do
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)
    agent = SalixAgent.TestSupport.new_agent_id()
    group = SalixStore.Ids.group_id_from_agent!(agent)

    ctx = %{
      agent_id: agent,
      group_id: group,
      tenant_id: SalixStore.Ids.tenant_id_from_group!(group),
      session_id: SalixStore.Ids.new_session_id(),
      billing_context: %{"billing_account_id" => "proactive-account"}
    }

    %{ctx: ctx}
  end

  defp args do
    %{
      "state" => %{"task" => "attach?", "input" => "send the screenshot"},
      "questions" => %{
        "need" => %{"type" => "noul", "instructions" => "Needs a file?"},
        "pick" => %{
          "type" => "choice",
          "instructions" => "Which file?",
          "criteria" => %{"c0" => "shot.png", "none" => "None"}
        }
      }
    }
  end

  test "records the decision under the Router identity without charging", %{ctx: ctx} do
    assert {:ok, answer} =
             Decide.proactive_file_decide_call(args(), ctx, remaining_budget_ms: 400)

    assert answer["answers"]["pick"]["choice"] == "c0"
    settle_receive({:decision_request, _, _, request})
    assert request["questions"] == args()["questions"]

    settle_receive({:decision_meter_before, before})
    assert before.entrypoint == "proactive_file"
    assert before.actor_type == "user"
    assert before.settlement == "record"
    assert before.billing_context["billing_account_id"] == "proactive-account"

    settle_receive({:decision_archive, %{boundary: :llm_request} = archived})
    assert archived.agent_id == ctx.agent_id
    assert archived.session_id == ctx.session_id
    assert archived.tenant_id == ctx.tenant_id
    assert archived.payload["options"]["billing_context"]["salix_group_id"] == ctx.group_id
    assert Jason.decode!(archived.payload["request_body"]) == request
    settle_receive({:decision_archive, %{boundary: :llm_response} = response})
    assert response.session_id == ctx.session_id
  end

  test "a platform-borne system call records its usage without charging", %{ctx: ctx} do
    assert {:ok, _answer} =
             Decide.system_call(args(), ctx,
               entrypoint: "proactive_tr_evaluate",
               settlement: "record"
             )

    settle_receive({:decision_meter_before, before})
    assert before.entrypoint == "proactive_tr_evaluate"
    assert before.actor_type == "system"
    assert before.settlement == "record"
  end

  test "a budget under 150 ms is never sent upstream or extended", %{ctx: ctx} do
    assert {:error, "budget_exhausted"} =
             Decide.proactive_file_decide_call(args(), ctx, remaining_budget_ms: 80)

    deadline = SystemsClock.monotonic_time(:millisecond) + 149

    assert {:error, "budget_exhausted"} =
             Decide.proactive_file_decide_call(args(), ctx, deadline: deadline)

    settle_refute_receive({:decision_meter_before, _})
    settle_refute_receive({:decision_request, _, _, _})
  end

  test "yields tight :llm capacity while a foreground decision still runs", %{ctx: ctx} do
    DecideFixture.put_env(:dependency_max_children_per_tenant, 3)
    held = for _ <- 1..2, do: hold_llm(ctx.tenant_id)

    assert {:error, "yielded"} =
             Decide.proactive_file_decide_call(args(), ctx, remaining_budget_ms: 400)

    settle_refute_receive({:decision_request, _, _, _})

    # The one free Tenant slot still serves the foreground caller.
    out = Jason.decode!(Decide.call(DecideFixture.args(), ctx))
    refute out["error"]
    settle_receive({:decision_request, _, _, _})

    Enum.each(held, &DependencyJob.cancel/1)
    assert {:ok, _} = Decide.proactive_file_decide_call(args(), ctx, remaining_budget_ms: 400)
    settle_receive({:decision_request, _, _, _})
  end

  test "its own rate limit leaves the shared decide budget untouched", %{ctx: ctx} do
    for _ <- 1..6,
        do: assert(:ok = Limits.admit_scope(ctx.tenant_id, ctx.group_id, :proactive_file))

    assert {:error, "rate_limited"} =
             Decide.proactive_file_decide_call(args(), ctx, remaining_budget_ms: 400)

    settle_refute_receive({:decision_request, _, _, _})
    assert :ok = Limits.admit(ctx.tenant_id, ctx.group_id)
    out = Jason.decode!(Decide.call(DecideFixture.args(), ctx))
    refute out["error"]
  end

  test "a waiting foreground call makes a yielding start fail at once" do
    DecideFixture.put_env(:dependency_max_children_per_tenant, 2)
    held = for _ <- 1..2, do: hold_llm("yield-busy")
    blocker = fn -> SystemsClock.sleep(:infinity) end
    {:ok, waiter} = DependencyJob.start(:llm, "yield-busy", blocker, wait: true)

    assert {:error, :dependency_yielded} =
             DependencyJob.start(:llm, "yield-idle", blocker, yield_when_tight: true)

    Enum.each([waiter | held], &DependencyJob.cancel/1)
    assert {:ok, job} = DependencyJob.start(:llm, "yield-idle", blocker, yield_when_tight: true)
    DependencyJob.cancel(job)
  end

  defp hold_llm(tenant) do
    {:ok, job} = DependencyJob.start(:llm, tenant, fn -> SystemsClock.sleep(:infinity) end)
    job
  end
end
