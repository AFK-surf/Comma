defmodule SalixStore.CodingSandboxesAlwaysOnTest do
  @moduledoc """
  An organization's always-on seats (`SalixStore.CodingSandboxes`): a lease
  is granted only within the seats of the quota tenant, counted under one
  lock across the tenants whose sandboxes share it, and a lower limit stops
  nothing.
  """
  use SystemsClock.Case, async: false

  alias SalixStore.{CodingSandboxes, Repo}

  @day_ms 86_400_000

  setup do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    # The organization's tenant, and a Team Workspace's tenant of its own from before 2026-12-01.
    org = "tnt_org_" <> SystemsRuntime.Proc.uuid()
    {:ok, org: org, team: "tnt_tw_" <> SystemsRuntime.Proc.uuid()}
  end

  # A running isolated sandbox of a Task in `tenant`.
  defp running!(tenant, conversation \\ nil) do
    conversation = conversation || "cnv_" <> SystemsRuntime.Proc.uuid()

    {:ok, workload} =
      CodingSandboxes.create(%{
        tenant_id: tenant,
        group_id: "grp_" <> tenant,
        conversation_id: conversation,
        workspace: "comma:grp_" <> tenant,
        agent_id: "agt_worker"
      })

    {:ok, workload} =
      CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "ready_at" => now_ms()})}
      end)

    workload
  end

  defp grant(quota, target, days \\ 30) do
    ref = if is_tuple(target), do: target, else: target.id

    CodingSandboxes.grant_keepalive(quota, ref, fn w ->
      {:ok, Map.put(w.spec, "keepalive_until", now_ms() + days * @day_ms)}
    end)
  end

  defp release(workload) do
    {:ok, _} =
      CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.put(w.spec, "keepalive_until", nil)}
      end)
  end

  defp occupied(quota), do: CodingSandboxes.always_on_usage(quota)["occupied"]
  defp now_ms, do: SystemsClock.system_time(:millisecond)

  test "no seats until the platform sets some; a limit is versioned and written only at the revision read",
       %{org: org} do
    assert %{"limit" => 0, "revision" => 0} = CodingSandboxes.always_on_limit(org)
    assert {:error, {:keepalive_limit_reached, 0}} = grant(org, running!(org))

    assert {:ok, %{"limit" => 2, "revision" => 1}} =
             CodingSandboxes.put_always_on_limit(org, 2, expected_revision: 0)

    # A write that read revision 0 does not undo the write that made revision 1.
    assert {:error, {:revision_conflict, %{"limit" => 2, "revision" => 1}}} =
             CodingSandboxes.put_always_on_limit(org, 9, expected_revision: 0)

    assert {:ok, %{"limit" => 3, "revision" => 2}} = CodingSandboxes.put_always_on_limit(org, 3)
    assert {:error, :invalid_limit} = CodingSandboxes.put_always_on_limit(org, 1001)
    assert {:error, :invalid_limit} = CodingSandboxes.put_always_on_limit(org, -1)
    assert %{"limit" => 3, "revision" => 2} = CodingSandboxes.always_on_limit(org)
  end

  test "a sandbox holds one seat while it runs with a live lease, and gives it back when it expires or stops",
       %{org: org} do
    {:ok, _} = CodingSandboxes.put_always_on_limit(org, 1)
    a = running!(org)
    b = running!(org)
    assert {:ok, granted} = grant(org, a, 1)
    assert granted.spec["keepalive_quota_tenant"] == org
    # Its renewal is no second seat.
    assert {:ok, _} = grant(org, a, 2)
    assert {:error, {:keepalive_limit_reached, 1}} = grant(org, b)
    assert occupied(org) == 1

    # An expired lease holds no seat.
    SystemsClock.advance(2 * @day_ms + 1)
    assert occupied(org) == 0
    assert {:ok, _} = grant(org, b)

    # A sandbox that stopped holds none either, and one not running is granted none.
    {:ok, _} = CodingSandboxes.update(b.id, &{:ok, Map.put(&1.spec, "state", "stopped")})
    assert occupied(org) == 0
    assert {:error, :sandbox_not_running} = grant(org, b)
    assert {:ok, _} = grant(org, a)
  end

  test "a lower limit stops nothing, refuses grants and renewals over it, and lets them in once the seats fit",
       %{org: org} do
    {:ok, _} = CodingSandboxes.put_always_on_limit(org, 10)
    sandboxes = for _ <- 1..8, do: running!(org)
    for w <- sandboxes, do: assert({:ok, _} = grant(org, w))
    {:ok, _} = CodingSandboxes.put_always_on_limit(org, 5)

    # The eight run on with their leases.
    assert occupied(org) == 8

    for w <- sandboxes do
      assert {:ok, %{spec: %{"state" => "ready"}}} = CodingSandboxes.get(w.id)
    end

    [first | rest] = sandboxes
    assert {:error, {:keepalive_limit_reached, 5}} = grant(org, running!(org))
    assert {:error, {:keepalive_limit_reached, 5}} = grant(org, first)

    # Three leases released: five seats in use, so a holder renews, and no sixth starts.
    rest |> Enum.take(3) |> Enum.each(&release/1)
    assert occupied(org) == 5
    assert {:ok, _} = grant(org, first)
    assert {:error, {:keepalive_limit_reached, 5}} = grant(org, running!(org))
  end

  test "a Team Workspace in a tenant of its own and an Agent Swarm in the organization's take the organization's last seat once",
       %{org: org, team: team} do
    {:ok, _} = CodingSandboxes.put_always_on_limit(org, 1)
    tw = running!(team)
    swarm = running!(org)

    # The Team Workspace's grant holds the seats' lock, uncommitted, until the
    # Swarm's grant on another connection waits for it.
    {:ok, swarm_grant} =
      Repo.transaction(fn ->
        assert {:ok, _} = grant(org, tw)
        swarm_grant = Task.async(fn -> grant(org, swarm) end)
        waiting_for_lock!(org)
        swarm_grant
      end)

    result = Task.await(swarm_grant, :infinity)
    assert {:error, {:keepalive_limit_reached, 1}} = result
    assert occupied(org) == 1

    assert {:ok, %{spec: %{"keepalive_quota_tenant" => ^org}}} = CodingSandboxes.get(tw.id)
    assert {:ok, %{spec: swarm_spec}} = CodingSandboxes.get(swarm.id)
    assert swarm_spec["keepalive_until"] == nil
  end

  test "a member sandbox's seat holds while its Task is reopening or ending, and a lease from before the marker counts",
       %{org: org} do
    {:ok, _} = CodingSandboxes.put_always_on_limit(org, 1)
    shared = running_member!(org)
    other = running!(org)
    assert {:ok, _} = grant(org, CodingSandboxes.task_ref(shared))

    for status <- ["reopening", "ending"] do
      attach!(shared, status)
      assert occupied(org) == 1
      assert {:error, {:keepalive_limit_reached, 1}} = grant(org, other)
    end

    # An idle Task holds no seat.
    attach!(shared, "idle")
    assert occupied(org) == 0

    # A lease written before seats were counted carries no marker: it counts
    # against its own tenant, and the operator sees it.
    legacy = running_member!(org)

    {:ok, _} =
      CodingSandboxes.update(CodingSandboxes.task_ref(legacy), fn w ->
        {:ok, Map.put(w.spec, "keepalive_until", now_ms() + @day_ms)}
      end)

    {:ok, legacy_machine} = CodingSandboxes.get(legacy.id)
    refute Map.has_key?(legacy_machine.spec, "keepalive_quota_tenant")
    assert CodingSandboxes.seat_of?(legacy_machine, org)
    refute CodingSandboxes.seat_of?(legacy_machine, "tnt_elsewhere")
    assert %{"occupied" => 1, "workloads" => [%{workload_id: id}]} = usage(org)
    assert id == legacy.id
    assert {:error, {:keepalive_limit_reached, 1}} = grant(org, other)
  end

  test "the seats in use are read in one snapshot, latest lease first", %{org: org} do
    {:ok, _} = CodingSandboxes.put_always_on_limit(org, 3)
    early = running!(org)
    late = running!(org)
    shared = running_member!(org)
    assert {:ok, _} = grant(org, early, 1)
    assert {:ok, _} = grant(org, late, 9)
    assert {:ok, _} = grant(org, CodingSandboxes.task_ref(shared), 5)

    assert %{"occupied" => 3, "workloads" => [first]} = CodingSandboxes.always_on_usage(org, 1)
    assert first.workload_id == late.id

    assert [l, s, e] = usage(org)["workloads"]
    assert {l.workload_id, s.workload_id, e.workload_id} == {late.id, shared.id, early.id}
    assert %{kind: "member_coding_sandbox", task_count: 1, state: "ready"} = s
    assert is_integer(s.started_at)

    # Inside a caller's transaction it reads as that transaction does.
    assert {:ok, %{"occupied" => 3}} = Repo.transaction(fn -> usage(org) end)
  end

  test "an idle stop's claim refuses later grants, and a lease granted first refuses the claim",
       %{org: org} do
    {:ok, _} = CodingSandboxes.put_always_on_limit(org, 2)

    held? = fn spec ->
      is_integer(spec["keepalive_until"]) and spec["keepalive_until"] > now_ms()
    end

    leased = running!(org)
    assert {:ok, _} = grant(org, leased)

    assert {:error, :lease_held} =
             CodingSandboxes.claim_idle_stop(leased.id, leased.generation, held?)

    idle = running!(org)
    assert {:error, :stale_generation} = CodingSandboxes.claim_idle_stop(idle.id, 99, held?)
    assert {:ok, _} = CodingSandboxes.claim_idle_stop(idle.id, idle.generation, held?)
    assert {:error, :sandbox_unavailable} = grant(org, idle)

    # The claim holds for the run however long its stop takes; the next run is free.
    SystemsClock.advance(3_600_000)
    assert {:error, :sandbox_unavailable} = grant(org, idle)

    {:ok, _} =
      CodingSandboxes.update(idle.id, &{:ok, Map.merge(&1.spec, %{"state" => "stopped"})})

    {:ok, _} = CodingSandboxes.advance(idle.id)

    {:ok, _} =
      CodingSandboxes.update(idle.id, &{:ok, Map.merge(&1.spec, %{"state" => "ready"})})

    assert {:ok, _} = grant(org, idle)
  end

  defp running_member!(tenant) do
    conversation = "cnv_" <> SystemsRuntime.Proc.uuid()
    group = "grp_" <> tenant

    {:ok, task} =
      CodingSandboxes.create(%{
        tenant_id: tenant,
        group_id: group,
        conversation_id: conversation,
        workspace: "comma:" <> group,
        agent_id: "agt_worker",
        member_user_id: "usr_" <> SystemsRuntime.Proc.uuid()
      })

    {:ok, _} =
      CodingSandboxes.update(task.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "ready_at" => now_ms()})}
      end)

    {:ok, task} = CodingSandboxes.get_by_conversation(tenant, conversation)
    task
  end

  defp attach!(task, status) do
    {:ok, _} =
      CodingSandboxes.update(CodingSandboxes.task_ref(task), fn w ->
        {:ok, Map.put(w.spec, "attachment_status", status)}
      end)
  end

  defp usage(quota), do: CodingSandboxes.always_on_usage(quota)

  # Another connection waits for this quota tenant's seats' lock.
  defp waiting_for_lock!(quota, tries \\ 6_000)

  defp waiting_for_lock!(_quota, 0),
    do: flunk("the second grant never waited for the seats' lock")

  defp waiting_for_lock!(quota, tries) do
    %{rows: [[waiting]]} =
      Repo.query!(
        """
        SELECT count(*), pg_sleep(0.005) FROM pg_locks
        WHERE locktype = 'advisory' AND NOT granted AND objsubid = 2
          AND classid::bigint = (hashtext($1)::bigint & 4294967295)
          AND objid::bigint = (hashtext($2)::bigint & 4294967295)
          AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
        """,
        ["coding-sandbox:" <> quota, "always-on"]
      )
      |> then(fn %{rows: [[count, _slept]]} -> %{rows: [[count]]} end)

    if waiting > 0, do: :ok, else: waiting_for_lock!(quota, tries - 1)
  end
end
