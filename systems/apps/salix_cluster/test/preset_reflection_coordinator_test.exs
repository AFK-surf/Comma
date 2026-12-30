defmodule SalixCluster.PresetReflectionCoordinatorTest do
  use SystemsClock.Case, async: false

  alias SalixCluster.PresetReflectionCoordinator
  alias SalixStore.{Ids, Loops, Repo}

  @now_ms 1_750_000_000_000

  setup do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "ten_coord_#{uniq}"
    group_id = "grp_coord_#{uniq}"
    agent_id = "agt_coord_#{uniq}"

    on_exit(fn ->
      Repo.query!("DELETE FROM agent_loops WHERE group_id = $1", [group_id], log: false)

      Repo.query!(
        "DELETE FROM salix_conversation_create_requests WHERE group_id = $1",
        [group_id],
        log: false
      )

      Repo.query!("DELETE FROM salix_conversations WHERE group_id = $1", [group_id], log: false)
    end)

    %{
      tenant_id: tenant_id,
      group_id: group_id,
      agent_id: agent_id,
      base_key: "cft-preset-loop-2h:#{group_id}"
    }
  end

  defp insert_request!(group_id, req_id, conv_id, created_at) do
    Repo.query!(
      """
      INSERT INTO salix_conversation_create_requests
        (group_id, request_identity, conversation_id, request_fingerprint, created_at)
      VALUES ($1, $2, $3, 'fp', $4)
      """,
      [group_id, req_id, conv_id, created_at],
      log: false
    )
  end

  defp insert_conversation!(group_id, conv_id, opts \\ []) do
    deleted_at = Keyword.get(opts, :deleted_at)

    Repo.query!(
      """
      INSERT INTO salix_conversations
        (group_id, conversation_id, revision, kind, status, deleted_at)
      VALUES ($1, $2, 1, 'agent_task', 'open', $3)
      """,
      [group_id, conv_id, deleted_at],
      log: false
    )
  end

  defp insert_loop!(tenant_id, group_id, agent_id, conv_id, status, config \\ nil) do
    id = Ids.new_loop_id()

    {:ok, _} =
      Loops.create(%{
        "id" => id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "agent_id" => agent_id,
        "session_id" => "ses_coord",
        "task_conversation_id" => conv_id,
        "name" => "Proactive reflection",
        "elf_sha256" => "deadbeef",
        "elf_path" => "/loops/cft-preset-reflection-2h.elf",
        "config" => config || %{"preset" => true, "cadence" => "2h"},
        "ifc" => %{"creator" => "system"},
        "status" => status,
        "created_at" => @now_ms
      })

    id
  end

  test "plan/4 covers empty history, ended, >50 generations, soft-delete, pending reuse, live refusal, and ignores malformed suffixes",
       %{tenant_id: tenant_id, group_id: group_id, agent_id: agent_id, base_key: base_key} do
    # 1. Empty history -> gen-0 base_key (and malformed/non-matching keys are ignored, never polluting gen 0)
    insert_request!(group_id, "#{base_key}:r0", "cnv_noise_0", @now_ms)
    insert_request!(group_id, "#{base_key}:rabc", "cnv_noise_abc", @now_ms)
    insert_request!(group_id, "#{base_key}:r01", "cnv_noise_01", @now_ms)

    assert {:ok, {:create, ^base_key}} =
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: @now_ms)

    assert {:ok, {:create, ^base_key}} =
             PresetReflectionCoordinator.plan(group_id, "2h", "seed", now_ms: @now_ms)

    # 2. Ended gen-0 -> restore allocates :r1, seed skips permanently
    insert_request!(group_id, base_key, "cnv_gen0", @now_ms)
    insert_conversation!(group_id, "cnv_gen0")
    insert_loop!(tenant_id, group_id, agent_id, "cnv_gen0", "ended")

    assert {:ok, {:create, "#{base_key}:r1"}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: @now_ms)

    assert {:ok, {:seed_skip, :already_attempted}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "seed", now_ms: @now_ms)

    # 3. Soft-deleted :r1 -> restore allocates :r2
    insert_request!(group_id, "#{base_key}:r1", "cnv_softdel_1", @now_ms)
    insert_conversation!(group_id, "cnv_softdel_1", deleted_at: ~U[2026-12-01 00:00:00Z])

    assert {:ok, {:create, "#{base_key}:r2"}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: @now_ms)

    # 4. Pending half-created Task on :r2 (request_task_loop leaves config empty until install) -> reused in place
    insert_request!(group_id, "#{base_key}:r2", "cnv_pending_2", @now_ms)
    insert_conversation!(group_id, "cnv_pending_2")
    pending_loop_id = insert_loop!(tenant_id, group_id, agent_id, "cnv_pending_2", "pending", %{})

    assert {:ok, {:reuse, "cnv_pending_2", "#{base_key}:r2"}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: @now_ms)

    # Clean up pending loop to test >50 generations
    Repo.query!("UPDATE agent_loops SET status = 'ended' WHERE id = $1", [pending_loop_id],
      log: false
    )

    # 5. 55 historical generations -> single indexed query allocates :r56 (no 50-attempt cap)
    for gen <- 3..55 do
      conv_id = "cnv_hist_#{gen}"
      insert_request!(group_id, "#{base_key}:r#{gen}", conv_id, @now_ms)
      insert_conversation!(group_id, conv_id)
      insert_loop!(tenant_id, group_id, agent_id, conv_id, "ended")
    end

    assert {:ok, {:create, "#{base_key}:r56"}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: @now_ms)

    assert {:ok, %{"supported" => true, "live_cadences" => []}} =
             PresetReflectionCoordinator.status(group_id, ["2h"])

    # 6. Live instances (active / paused / failed) -> refused with :already_exists
    insert_request!(group_id, "#{base_key}:r56", "cnv_live_56", @now_ms)
    insert_conversation!(group_id, "cnv_live_56")
    live_id = insert_loop!(tenant_id, group_id, agent_id, "cnv_live_56", "active")

    for status <- ~w(active paused failed) do
      Repo.query!("UPDATE agent_loops SET status = $1 WHERE id = $2", [status, live_id],
        log: false
      )

      assert {:error, :already_exists} ==
               PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: @now_ms)

      assert {:ok, {:seed_skip, :already_exists}} ==
               PresetReflectionCoordinator.plan(group_id, "2h", "seed", now_ms: @now_ms)

      assert {:ok, %{"supported" => true, "live_cadences" => ["2h"]}} =
               PresetReflectionCoordinator.status(group_id, ["2h"])
    end
  end

  test "fresh unpublished reservation returns :in_progress, while hard-deleted / expired reservation advances to next generation",
       %{tenant_id: tenant_id, group_id: group_id, agent_id: agent_id, base_key: base_key} do
    # 1. Fresh unpublished reservation (within 2m TTL) -> :in_progress (never jumps generations)
    insert_request!(group_id, base_key, "cnv_inflight_0", @now_ms - 30_000)

    assert {:error, :in_progress} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: @now_ms)

    assert {:ok, {:seed_skip, :in_progress}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "seed", now_ms: @now_ms)

    # 2. Once past the 2m TTL (e.g., hard-deleted task whose conversation + loop rows were purged,
    #    leaving only the create_request tombstone), restore advances to :r1 and seed still skips!
    after_ttl_ms = @now_ms + 120_001

    assert {:ok, {:create, "#{base_key}:r1"}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: after_ttl_ms)

    assert {:ok, {:seed_skip, :already_attempted}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "seed", now_ms: after_ttl_ms)

    # 3. Null created_at on an unpublished tombstone also advances cleanly instead of wedging 409.
    insert_request!(group_id, "#{base_key}:r1", "cnv_null_ts_1", nil)

    assert {:ok, {:create, "#{base_key}:r2"}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: after_ttl_ms)

    # 4. Full restore -> hard-delete task cleanup -> restore again regression:
    #    simulate :r2 restored & active, then task + loop hard-deleted, then >2m later restore allocates :r3.
    insert_request!(group_id, "#{base_key}:r2", "cnv_restored_2", after_ttl_ms)
    insert_conversation!(group_id, "cnv_restored_2")
    insert_loop!(tenant_id, group_id, agent_id, "cnv_restored_2", "active")

    assert {:error, :already_exists} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore", now_ms: after_ttl_ms)

    # Hard-delete conversation + loop rows (reservation row remains as tombstone).
    Repo.query!(
      "DELETE FROM agent_loops WHERE group_id = $1 AND task_conversation_id = $2",
      [group_id, "cnv_restored_2"],
      log: false
    )

    Repo.query!(
      "DELETE FROM salix_conversations WHERE group_id = $1 AND conversation_id = $2",
      [group_id, "cnv_restored_2"],
      log: false
    )

    # After TTL window, restore succeeds with :r3 instead of wedging on :in_progress.
    assert {:ok, {:create, "#{base_key}:r3"}} ==
             PresetReflectionCoordinator.plan(group_id, "2h", "restore",
               now_ms: after_ttl_ms + 120_001
             )
  end
end
