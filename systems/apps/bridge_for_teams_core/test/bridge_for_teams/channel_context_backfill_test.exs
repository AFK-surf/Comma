defmodule BridgeForTeams.ChannelContextBackfillTest do
  use BridgeForTeams.DataCase, async: false

  import ExUnit.CaptureLog

  alias BridgeForTeams.ChannelContextBackfill, as: Drainer
  alias BridgeForTeams.Schema.{Organization, Project}

  defmodule SmallPoolRepo do
    use Ecto.Repo, otp_app: :salix_store, adapter: Ecto.Adapters.Postgres
  end

  alias SalixStore.{
    ChannelContextBackfill,
    GroupTriage,
    Repo,
    SlackGroupTriage,
    TriageProductRuntime
  }

  @marker "channel_context_table_v1"

  setup do
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])

    on_exit(fn ->
      Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])

      Repo.query!(
        "DELETE FROM triage_channel_context_entries WHERE tenant_id LIKE 'ccbf-%' OR project_id LIKE 'ccbf-%'"
      )

      Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id LIKE 'ccbf-%'")
      Repo.query!("DELETE FROM lark_suite_triage_sources WHERE tenant_id LIKE 'ccbf-%'")
      Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id LIKE 'ccbf-%'")
      Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id LIKE 'ccbf-%'")
    end)

    :ok
  end

  test "state machine boundaries: missing pause, idempotent pause, jsonb_typeof, paused->skipped->skipped->re-add, and running resume idempotency" do
    # 1. pause_writes on missing row inserts paused (never 0-row no-op)
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes()
    ev = read_marker!()
    assert ev["phase"] == "paused"
    assert ev["manual_pause"] === true
    assert ev["prev_complete"] === false
    assert ev["requires_rescan"] === true

    # 2. Consecutive pause_writes(require_rescan: false) from valid complete preserves prev_complete: true
    put_marker!(%{
      "phase" => "complete",
      "failed" => 0,
      "backfill_complete" => true,
      "families_completed" => ["lark_suite", "slack"]
    })

    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: false)
    ev1 = read_marker!()
    assert ev1["prev_complete"] === true
    assert ev1["requires_rescan"] === false

    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: false)
    ev2 = read_marker!()
    assert ev2["prev_complete"] === true
    assert ev2["requires_rescan"] === false

    # Safe resume restores complete directly
    assert {:ok, :complete} = ChannelContextBackfill.resume_writes()
    assert TriageProductRuntime.channel_context_writes_enabled?()

    # 3. JSON string "0" / "true" rejected by jsonb_typeof in prev_complete calculation
    for bad <- [
          %{
            "phase" => "complete",
            "failed" => "0",
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"]
          },
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => "true",
            "families_completed" => ["lark_suite", "slack"]
          }
        ] do
      put_marker!(bad)
      assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: false)
      p_ev = read_marker!()
      assert p_ev["prev_complete"] === false
      assert p_ev["requires_rescan"] === true
    end

    # 3b. Malformed paused (prev_complete: true with nil / missing / "false" requires_rescan)
    #     cannot be laundered by default pause_writes(require_rescan: false)
    for bad_paused <- [
          %{
            "phase" => "paused",
            "manual_pause" => true,
            "prev_complete" => true,
            "requires_rescan" => nil
          },
          %{"phase" => "paused", "manual_pause" => true, "prev_complete" => true},
          %{
            "phase" => "paused",
            "manual_pause" => true,
            "prev_complete" => true,
            "requires_rescan" => "false"
          }
        ] do
      put_marker!(bad_paused)
      assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: false)
      p_ev = read_marker!()
      assert p_ev["requires_rescan"] === true
      assert p_ev["prev_complete"] === false
      assert {:ok, :running} = ChannelContextBackfill.resume_writes()
    end

    # 3c. Malformed skipped_not_deployed (manual_pause: nil / "false") fails closed in open_after_rollout
    #     and is conservatively latched to manual_pause: true by mark_skipped_not_deployed
    for bad_mp <- [nil, "false"] do
      put_marker!(%{
        "phase" => "skipped_not_deployed",
        "failed" => 0,
        "backfill_complete" => false,
        "manual_pause" => bad_mp,
        "requires_rescan" => true
      })

      assert {:error, :invalid_marker} = ChannelContextBackfill.open_after_rollout()
      assert {:ok, :skipped_not_deployed} = ChannelContextBackfill.mark_skipped_not_deployed()
      assert read_marker!()["manual_pause"] === true
    end

    # 4. paused -> skipped -> skipped -> re-add preserves manual_pause: true & requires_rescan: true
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: false)
    assert {:ok, :skipped_not_deployed} = ChannelContextBackfill.mark_skipped_not_deployed()
    assert {:ok, :skipped_not_deployed} = ChannelContextBackfill.mark_skipped_not_deployed()
    sk_ev = read_marker!()
    assert sk_ev["phase"] == "skipped_not_deployed"
    assert sk_ev["manual_pause"] === true
    assert sk_ev["requires_rescan"] === true

    # Re-add post-rollout open_after_rollout MUST NOT auto-unpause manual_pause!
    assert {:ok, :paused} = ChannelContextBackfill.open_after_rollout()
    assert read_marker!()["phase"] == "skipped_not_deployed"

    # 5. resume_writes starts fresh running with explicit failed: 0, processed: 0;
    #    calling resume_writes() again while running is idempotent (keeps cutover_at_ms & cursor)
    assert {:ok, :running} = ChannelContextBackfill.resume_writes()
    run1 = read_marker!()
    assert run1["phase"] == "running"
    assert run1["family"] == "lark_suite"
    assert run1["failed"] === 0
    assert run1["processed"] === 0
    assert run1["backfill_complete"] === false
    assert run1["manual_pause"] === false
    assert run1["requires_rescan"] === false
    assert is_integer(run1["cutover_at_ms"]) and run1["cutover_at_ms"] > 0

    custom_cursor = %{
      "tenant_id" => "ccbf-t1",
      "provider" => "feishu",
      "chat_id" => "oc_1",
      "connect_id" => "con_1"
    }

    put_marker!(Map.put(run1, "cursor", custom_cursor))
    assert {:ok, :running} = ChannelContextBackfill.resume_writes()
    run2 = read_marker!()
    assert run2["cutover_at_ms"] == run1["cutover_at_ms"]
    assert run2["cursor"] == custom_cursor
  end

  test "end-to-end BFT removal + skipped/failed handoff + direct re-add blocks writes until fresh two-family scan completes" do
    tag = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = "ccbf-e2e-#{tag}"
    group = "ccbf-grp-#{tag}"
    {org, project} = insert_bft_org_project!(tenant, group, tag)
    _ = org

    seed_lark_chat!(tenant, group, "con_l_#{tag}", "oc_#{tag}", nil)
    seed_slack_chat!(tenant, group, "con_s_#{tag}", "C_#{tag}", nil)

    # Start from complete
    put_marker!(%{
      "phase" => "complete",
      "failed" => 0,
      "backfill_complete" => true,
      "families_completed" => ["lark_suite", "slack"]
    })

    # Pre-removal mandatory pause_writes(require_rescan: true)
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: true)
    # Handoff open_task_feed is skipped/failed (no mark_skipped_not_deployed called),
    # and next release directly re-adds BFT: open_after_rollout keeps it paused!
    assert {:ok, :paused} = ChannelContextBackfill.open_after_rollout()
    refute TriageProductRuntime.channel_context_writes_enabled?()

    # First channel write BEFORE new two-family scan completes MUST fail closed!
    bind = %{
      tenant_id: tenant,
      provider: "slack",
      connect_id: "con_s_#{tag}",
      chat_id: "C_#{tag}",
      channel_key: "slack:C_#{tag}",
      authority_generation: 1
    }

    assert {:error, :channel_writes_disabled} =
             TriageProductRuntime.record_group_triage_context(
               project.id,
               "agt-1",
               "b-before-scan",
               [explicit_candidate("主题", "值", "slack://T/C/1", 1_767_225_600_000)],
               channel: bind
             )

    # Start co-located drainer and call BridgeForTeams.ChannelContextBackfill.resume_writes
    {:ok, pid} =
      start_supervised(
        {Drainer,
         name: :"drainer_e2e_#{tag}",
         page_size: 1,
         page_ms: 10,
         closed_ms: 500,
         complete_recheck_ms: 500}
      )

    # resume_writes starts fresh running (NEVER restores old complete!)
    assert {:ok, :running} = Drainer.resume_writes(server: pid)
    drain_until_complete!(pid)

    assert TriageProductRuntime.channel_context_writes_enabled?()

    # Both families reconciled with project.id and authority_generation >= 1
    %{rows: [[lark_proj, lark_gen]]} =
      Repo.query!(
        "SELECT knowledge_project_id, authority_generation FROM lark_suite_triage_chats WHERE tenant_id = $1 AND chat_id = $2",
        [tenant, "oc_#{tag}"]
      )

    %{rows: [[slack_proj, slack_gen, slack_min_ms]]} =
      Repo.query!(
        "SELECT knowledge_project_id, authority_generation, min_evidence_at_ms FROM slack_group_triage_chats WHERE tenant_id = $1 AND chat_id = $2",
        [tenant, "C_#{tag}"]
      )

    assert lark_proj == project.id and lark_gen >= 1
    assert slack_proj == project.id and slack_gen >= 1

    # Now channel write succeeds!
    assert {:ok, %{"active_count" => 1}} =
             TriageProductRuntime.record_group_triage_context(
               project.id,
               "agt-1",
               "b-after-scan",
               [explicit_candidate("主题", "值", "slack://T/C/2", slack_min_ms + 1_000)],
               channel: %{bind | authority_generation: slack_gen}
             )
  end

  test "no-restart reopen, single-timer invariant on rapid kicks, and pure split-pod warning without completing" do
    tag = SystemsRuntime.Proc.unique_integer([:positive])

    # 1. Pure split pod simulation (缺仓模拟、未启独立分体 BEAM):
    #    test both missing first repo (SalixStore.Repo) and missing second repo (BridgeForTeams.Repo)
    assert {:ok, :opened} = ChannelContextBackfill.open_after_rollout()

    for {suffix, missing_repos} <- [
          {"salix", [:ccbf_missing_salix_repo, BridgeForTeams.Repo]},
          {"bft", [SalixStore.Repo, :ccbf_missing_repo_test]}
        ] do
      log =
        capture_log(fn ->
          {:ok, split_pid} =
            start_supervised(
              {Drainer,
               name: :"drainer_split_#{suffix}_#{tag}", repos: missing_repos, closed_ms: 60_000},
              id: :"split_drainer_#{suffix}"
            )

          _ = :sys.get_state(split_pid)
          SystemsClock.sleep(5)
          _ = :sys.get_state(split_pid)
        end)

      assert log =~ "SalixStore.Repo or BridgeForTeams.Repo absent"
      refute TriageProductRuntime.channel_context_writes_enabled?()
      assert read_marker!()["phase"] == "running"
    end

    # 2. Already-running co-located node: complete -> pause(require_rescan: true) -> resume -> complete via kick/0
    {:ok, pid} =
      start_supervised(
        {Drainer,
         name: :"drainer_reopen_#{tag}",
         resolve_project_fn: fn _, _ -> :none end,
         page_ms: 10,
         closed_ms: 5_000,
         complete_recheck_ms: 50},
        id: :reopen_drainer
      )

    drain_until_complete!(pid)
    assert TriageProductRuntime.channel_context_writes_enabled?()

    # Pause with require_rescan: true, then resume via Drainer.resume_writes (kick wakes immediately!)
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: true)
    assert {:ok, :running} = Drainer.resume_writes(server: pid)
    drain_until_complete!(pid)
    assert TriageProductRuntime.channel_context_writes_enabled?()

    # External reopen (without kick) still converges via @complete_recheck_ms!
    assert {:ok, :running} = ChannelContextBackfill.resume_writes(force_rescan: true)
    drain_until_complete!(pid)
    assert TriageProductRuntime.channel_context_writes_enabled?()

    # 3. Rapid repeated kick/1 truly cancels live old timer (complete_recheck_ms: 5_000) and keeps 1 active timer ref
    {:ok, kick_pid} =
      start_supervised(
        {Drainer,
         name: :"drainer_kick_#{tag}",
         resolve_project_fn: fn _, _ -> :none end,
         page_ms: 10,
         closed_ms: 5_000,
         complete_recheck_ms: 5_000},
        id: :kick_drainer
      )

    SystemsClock.sleep(20)
    t1 = :sys.get_state(kick_pid).timer
    assert t1 != nil
    assert is_integer(:erlang.read_timer(t1))
    Drainer.kick(kick_pid)
    t2 = :sys.get_state(kick_pid).timer
    assert t2 != nil and t1 != t2
    assert :erlang.read_timer(t1) == false
    for _ <- 1..10, do: Drainer.kick(kick_pid)
    st = :sys.get_state(kick_pid)
    assert st.timer != nil
    assert st.tick_seq >= 11
  end

  test "multi-page fixed cutover_at_ms, invalid family rejection, mid-page unavailable, CAS race, FOR SHARE fence & lock timeout" do
    tag = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = "ccbf-conc-#{tag}"
    group = "ccbf-grp-#{tag}"

    seed_lark_chat!(tenant, group, "con_l1_#{tag}", "oc_1_#{tag}", nil)
    seed_lark_chat!(tenant, group, "con_l2_#{tag}", "oc_2_#{tag}", nil)
    seed_slack_chat!(tenant, group, "con_s1_#{tag}", "C_1_#{tag}", nil)

    # 1. Forged invalid family rejected by allowlist
    put_marker!(%{
      "phase" => "running",
      "family" => "discord",
      "cursor" => nil,
      "families_completed" => [],
      "cutover_at_ms" => 1_767_225_600_000,
      "failed" => 0,
      "processed" => 0,
      "backfill_complete" => false
    })

    assert {:error, :invalid_marker} =
             ChannelContextBackfill.run_page(fn _, _ -> :none end, page_size: 1)

    # Forged slack with empty families_completed rejected
    put_marker!(%{
      "phase" => "running",
      "family" => "slack",
      "cursor" => nil,
      "families_completed" => [],
      "cutover_at_ms" => 1_767_225_600_000,
      "failed" => 0,
      "processed" => 0,
      "backfill_complete" => false
    })

    assert {:error, :invalid_marker} =
             ChannelContextBackfill.run_page(fn _, _ -> :none end, page_size: 1)

    # 2. Multi-page lark_suite -> slack keeps cutover_at_ms strictly fixed
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    assert {:ok, :opened} = ChannelContextBackfill.open_after_rollout()
    initial_ms = read_marker!()["cutover_at_ms"]

    # Mid-page :unavailable leaves cursor & marker untouched
    assert {:error, :unavailable} =
             ChannelContextBackfill.run_page(fn _, _ -> {:error, :unavailable} end, page_size: 1)

    assert read_marker!()["cursor"] == nil
    assert read_marker!()["cutover_at_ms"] == initial_ms

    # Advance page 1 of lark_suite
    assert {:ok, %{done: false}} =
             ChannelContextBackfill.run_page(fn _, _ -> {:ok, "ccbf-p-#{tag}"} end, page_size: 1)

    mid_ev = read_marker!()
    assert mid_ev["cutover_at_ms"] == initial_ms
    assert mid_ev["family"] == "lark_suite"
    assert is_map(mid_ev["cursor"])

    # 3. 2-connection FOR UPDATE pauser blocks run_page -> {:error, :marker_advanced} with 0 resolve_fn calls & 0 chat mutations!
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    assert {:ok, :opened} = ChannelContextBackfill.open_after_rollout()
    parent = SystemsRuntime.Proc.self()

    %{rows: [[before_proj, before_gen]]} =
      Repo.query!(
        "SELECT knowledge_project_id, authority_generation FROM lark_suite_triage_chats WHERE tenant_id = $1 AND chat_id = $2",
        [tenant, "oc_2_#{tag}"]
      )

    pauser =
      Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[p_pid]]} = Repo.query!("SELECT pg_backend_pid()", [])

          Repo.query!(
            "SELECT evidence FROM salix_cutover_markers WHERE name = $1 FOR UPDATE",
            [@marker]
          )

          send(parent, {:pauser_locked, p_pid})

          receive do
            :commit_pause ->
              Repo.query!(
                """
                UPDATE salix_cutover_markers
                SET completed_at = now(),
                    evidence = '{"phase":"paused","failed":0,"backfill_complete":false,"manual_pause":true,"requires_rescan":true}'::jsonb
                WHERE name = $1
                """,
                [@marker]
              )
          end
        end)
      end)

    pauser_pid =
      receive do
        {:pauser_locked, p} -> p
      end

    # Prove mark_skipped_not_deployed propagates lock_timeout error loudly when marker is locked!
    assert {:error, {:channel_context_backfill_reset_failed, _reason}} =
             ChannelContextBackfill.mark_skipped_not_deployed(lock_timeout_ms: 80)

    resolve_calls = :atomics.new(1, [])

    runner =
      Task.async(fn ->
        ChannelContextBackfill.run_page(
          fn _, _ ->
            :atomics.add(resolve_calls, 1, 1)
            {:ok, "ccbf-p-different-#{tag}"}
          end,
          page_size: 10,
          lock_timeout_ms: 5_000
        )
      end)

    wait_until_blocked_by!(pauser_pid)
    send(pauser.pid, :commit_pause)
    assert {:ok, _} = Task.await(pauser, :infinity)
    assert {:error, :marker_advanced} = Task.await(runner, :infinity)
    assert :atomics.get(resolve_calls, 1) == 0

    %{rows: [[after_proj, after_gen]]} =
      Repo.query!(
        "SELECT knowledge_project_id, authority_generation FROM lark_suite_triage_chats WHERE tenant_id = $1 AND chat_id = $2",
        [tenant, "oc_2_#{tag}"]
      )

    assert {after_proj, after_gen} == {before_proj, before_gen}
  end

  test "saturated pool_size: 1 repo fails fast (<1s) without late overwrite on mark_skipped_not_deployed and open_after_rollout" do
    put_marker!(%{
      "phase" => "complete",
      "failed" => 0,
      "backfill_complete" => true,
      "families_completed" => ["lark_suite", "slack"]
    })

    before_ev = read_marker!()
    small_opts = Repo.config() |> Keyword.put(:pool_size, 1) |> Keyword.delete(:name)
    start_supervised!({SmallPoolRepo, small_opts})

    parent = SystemsRuntime.Proc.self()

    holder =
      Task.async(fn ->
        SmallPoolRepo.transaction(fn ->
          send(parent, :pool_saturated)

          receive do
            :release -> :ok
          end
        end)
      end)

    receive do
      :pool_saturated -> :ok
    end

    t0 = SystemsClock.monotonic_time(:millisecond)

    assert {:error, {:channel_context_backfill_reset_failed, _}} =
             ChannelContextBackfill.mark_skipped_not_deployed(
               repo: SmallPoolRepo,
               lock_timeout_ms: 200
             )

    assert {:error, _} =
             ChannelContextBackfill.open_after_rollout(
               repo: SmallPoolRepo,
               lock_timeout_ms: 200
             )

    elapsed_ms = SystemsClock.monotonic_time(:millisecond) - t0
    assert elapsed_ms < 1_000

    send(holder.pid, :release)
    assert {:ok, :ok} = Task.await(holder, :infinity)
    assert read_marker!() == before_ev
  end

  test "missing-row concurrent pause_writes vs open_after_rollout never overwrites committed pause" do
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    parent = SystemsRuntime.Proc.self()

    # Conn A inserts paused inside an uncommitted transaction
    pauser =
      Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[a_pid]]} = Repo.query!("SELECT pg_backend_pid()", [])

          Repo.query!(
            """
            INSERT INTO salix_cutover_markers (name, completed_at, evidence)
            VALUES ($1, now(), '{"phase":"paused","failed":0,"backfill_complete":false,"manual_pause":true,"prev_complete":false,"requires_rescan":true}'::jsonb)
            """,
            [@marker]
          )

          send(parent, {:a_inserted, a_pid})

          receive do
            :commit_a -> :ok
          end
        end)
      end)

    a_pid =
      receive do
        {:a_inserted, p} -> p
      end

    # Conn B calls open_after_rollout while row is uncommitted -> blocks on A's unique key
    opener =
      Task.async(fn -> ChannelContextBackfill.open_after_rollout(lock_timeout_ms: 5_000) end)

    wait_until_blocked_by!(a_pid)
    send(pauser.pid, :commit_a)

    assert {:ok, :ok} = Task.await(pauser, :infinity)
    assert {:ok, :paused} = Task.await(opener, :infinity)

    ev = read_marker!()
    assert ev["phase"] == "paused"
    assert ev["manual_pause"] === true
    assert ev["requires_rescan"] === true
    assert {:ok, :closed} = ChannelContextBackfill.run_page(fn _, _ -> :none end)
    refute TriageProductRuntime.channel_context_writes_enabled?()
    assert {:ok, :running} = ChannelContextBackfill.resume_writes()
  end

  test "Slack last-page CAS conflict with reverse FOR SHARE blocking and empty-family / mid-scan matrix" do
    tag = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = "ccbf-slack-cas-#{tag}"
    group = "ccbf-grp-#{tag}"

    # 1. Both families empty -> lark_suite -> slack -> complete
    Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id LIKE 'ccbf-%'")
    Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id LIKE 'ccbf-%'")
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    assert {:ok, :opened} = ChannelContextBackfill.open_after_rollout()
    ms_empty = read_marker!()["cutover_at_ms"]
    assert {:ok, %{done: false}} = ChannelContextBackfill.run_page(fn _, _ -> :none end)
    assert read_marker!()["family"] == "slack"
    assert read_marker!()["cutover_at_ms"] == ms_empty
    assert {:ok, %{done: true}} = ChannelContextBackfill.run_page(fn _, _ -> :none end)
    assert TriageProductRuntime.channel_context_writes_enabled?()

    # 2. Single-family (only Slack has chat) + mid-scan channel write rejected
    seed_slack_chat!(tenant, group, "con_s_#{tag}", "C_#{tag}", nil)
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    assert {:ok, :opened} = ChannelContextBackfill.open_after_rollout()
    ms_single = read_marker!()["cutover_at_ms"]
    assert {:ok, %{done: false}} = ChannelContextBackfill.run_page(fn _, _ -> :none end)
    mid = read_marker!()
    assert mid["family"] == "slack"
    assert mid["families_completed"] == ["lark_suite"]
    assert mid["cutover_at_ms"] == ms_single

    # Mid-scan write MUST fail closed
    assert {:error, :channel_writes_disabled} =
             TriageProductRuntime.record_group_triage_context(
               "ccbf-proj-#{tag}",
               "agt-1",
               "b-mid",
               [explicit_candidate("主题", "值", "slack://T/C/1", 1_767_225_600_000)],
               channel: %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: "con_s_#{tag}",
                 chat_id: "C_#{tag}",
                 channel_key: "slack:C_#{tag}",
                 authority_generation: 1
               }
             )

    # 3. Slack last-page real CAS conflict: inside resolve_fn (while run_page holds FOR SHARE),
    #    independent pauser blocks on run_page's FOR SHARE, mark_skipped_not_deployed times out loudly,
    #    then reconcile commits, pauser commits paused, and page-end CAS hits num_rows == 0 (done: false)!
    pauser_ref = :ets.new(:ccbf_pauser_ref, [:set, :public])

    resolve_fn = fn _t, _g ->
      %{rows: [[runner_pid]]} = Repo.query!("SELECT pg_backend_pid()", [])

      pauser_task =
        Task.async(fn ->
          ChannelContextBackfill.pause_writes(require_rescan: true, lock_timeout_ms: 5_000)
        end)

      :ets.insert(pauser_ref, {:task, pauser_task})
      wait_until_blocked_by!(runner_pid)

      skip_task =
        Task.async(fn ->
          ChannelContextBackfill.mark_skipped_not_deployed(lock_timeout_ms: 80)
        end)

      assert {:error, {:channel_context_backfill_reset_failed, _}} =
               Task.await(skip_task, :infinity)

      {:ok, "ccbf-proj-#{tag}"}
    end

    assert {:ok, %{done: false}} = ChannelContextBackfill.run_page(resolve_fn, page_size: 10)
    [{:task, pauser_task}] = :ets.lookup(pauser_ref, :task)
    :ets.delete(pauser_ref)

    assert {:ok, :paused} = Task.await(pauser_task, :infinity)
    assert read_marker!()["phase"] == "paused"
    assert read_marker!()["requires_rescan"] === true
    refute TriageProductRuntime.channel_context_writes_enabled?()
    assert {:ok, :closed} = ChannelContextBackfill.run_page(fn _, _ -> :none end)
  end

  defp wait_until_blocked_by!(blocker_pid, attempts \\ 100) when attempts > 0 do
    %{rows: rows} =
      Repo.query!(
        "SELECT pid FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid))",
        [blocker_pid]
      )

    if rows != [] do
      :ok
    else
      SystemsClock.sleep(10)
      wait_until_blocked_by!(blocker_pid, attempts - 1)
    end
  end

  defp drain_until_complete!(pid, attempts \\ 60) when attempts > 0 do
    _ = :sys.get_state(pid)

    if TriageProductRuntime.channel_context_writes_enabled?() do
      :ok
    else
      SystemsClock.sleep(15)
      drain_until_complete!(pid, attempts - 1)
    end
  end

  defp read_marker! do
    %{rows: [[ev]]} =
      Repo.query!("SELECT evidence FROM salix_cutover_markers WHERE name = $1", [@marker])

    ev
  end

  defp put_marker!(ev) do
    Repo.query!(
      """
      INSERT INTO salix_cutover_markers (name, completed_at, evidence)
      VALUES ($1, now(), $2)
      ON CONFLICT (name) DO UPDATE SET completed_at = now(), evidence = EXCLUDED.evidence
      """,
      [@marker, ev]
    )
  end

  defp insert_bft_org_project!(tenant_id, group_id, tag) do
    org =
      BridgeForTeams.Repo.insert!(%Organization{
        name: "CCBF Org #{tag}",
        slug: "ccbf-org-#{tag}",
        salix_tenant_id: tenant_id,
        billing_account_id:
          "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(tag), 12, "0")}",
        status: "active"
      })

    project =
      BridgeForTeams.Repo.insert!(%Project{
        org_id: org.id,
        name: "CCBF Project #{tag}",
        slug: "ccbf-proj-#{tag}",
        salix_group_id: group_id,
        status: "active",
        kind: "standard"
      })

    {org, project}
  end

  defp seed_lark_chat!(tenant_id, group_id, connect_id, chat_id, project_id) do
    {:ok, _} =
      GroupTriage.upsert_source(%{
        tenant_id: tenant_id,
        provider: "feishu",
        connect_id: connect_id,
        group_id: group_id,
        router_agent_id: "agt-l-#{connect_id}",
        enabled: true
      })

    {:ok, _} =
      GroupTriage.add_or_enable_chat(%{
        tenant_id: tenant_id,
        provider: "feishu",
        connect_id: connect_id,
        chat_id: chat_id,
        group_id: group_id,
        chat_name: "Lark Chat",
        knowledge_project_id: project_id
      })
  end

  defp seed_slack_chat!(tenant_id, group_id, connect_id, chat_id, project_id) do
    {:ok, _} =
      SlackGroupTriage.upsert_source(%{
        tenant_id: tenant_id,
        provider: "slack",
        connect_id: connect_id,
        group_id: group_id,
        router_agent_id: "agt-s-#{connect_id}",
        enabled: true
      })

    {:ok, _} =
      SlackGroupTriage.add_or_enable_chat(%{
        tenant_id: tenant_id,
        provider: "slack",
        connect_id: connect_id,
        chat_id: chat_id,
        group_id: group_id,
        chat_name: "Slack Chat",
        knowledge_project_id: project_id
      })
  end

  defp explicit_candidate(subject, value, source_ref, ts_ms) do
    %{
      "kind" => "project_fact",
      "subject" => subject,
      "value" => value,
      "confidence" => "explicit",
      "source_refs" => [source_ref],
      "source_attribution" => [
        %{
          "source_ref" => source_ref,
          "actor_id" => "slack:U1",
          "message_ts" => ts_ms,
          "ts_verified" => true
        }
      ]
    }
  end
end
