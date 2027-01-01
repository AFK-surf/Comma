defmodule SalixAgent.SubscriptionAuthRecoveryTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{AccountPool, SubscriptionQuotaWorker}
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixStore.Stations.Events

  @storage_key :binary.copy(<<9>>, 32)

  defmodule FakeWorker do
    use GenServer

    def start_link(fun), do: GenServer.start_link(__MODULE__, fun)
    def init(fun), do: {:ok, fun}

    def handle_call({:start, id, data, reply_to}, _from, fun) do
      SystemsRuntime.Task.start(fn ->
        cmd = Jason.decode!(data)

        case fun.(cmd) do
          {:error, status, code} ->
            SystemsRuntime.Proc.send(
              reply_to,
              {:subscription, id, %{"type" => "error", "status" => status, "code" => code}}
            )

          result ->
            SystemsRuntime.Proc.send(
              reply_to,
              {:subscription, id,
               %{"type" => "data", "data" => Base.encode64(Jason.encode!(result))}}
            )

            SystemsRuntime.Proc.send(reply_to, {:subscription, id, %{"type" => "done"}})
        end
      end)

      {:reply, :ok, fun}
    end

    def handle_cast(_, state), do: {:noreply, state}
  end

  setup do
    old_worker = SystemsRuntime.get_env(:salix_agent, :subscription_worker)
    old_key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key)
    SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, @storage_key)

    on_exit(fn ->
      if old_worker,
        do: SystemsRuntime.put_env(:salix_agent, :subscription_worker, old_worker),
        else: SystemsRuntime.delete_env(:salix_agent, :subscription_worker)

      if old_key,
        do: SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, old_key),
        else: SystemsRuntime.delete_env(:salix_agent, :subscription_storage_key)
    end)

    {:ok, tenant: SalixStore.Ids.new_tenant_id()}
  end

  test "SubscriptionStore.public/1 treats active refresh claims as active and never leaks outage_dismissed_epoch",
       %{tenant: tenant} do
    now = SystemsClock.system_time(:second)

    refreshing =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => now + 60,
        "outage_dismissed_epoch" => "abc123"
      })

    public_refreshing = Store.public(refreshing)
    assert public_refreshing["status"] == "active"
    refute Map.has_key?(public_refreshing, "outage_dismissed_epoch")
    refute Map.has_key?(public_refreshing, "refresh_deadline")

    confirmed =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => nil,
        "outage_dismissed_epoch" => "def456"
      })

    public_confirmed = Store.public(confirmed)
    assert public_confirmed["status"] == "reauthorization_required"
    refute Map.has_key?(public_confirmed, "outage_dismissed_epoch")

    # Reconnect clears outage_dismissed_epoch and rotates credential_revision.
    {:ok, reconnected} =
      Store.connect(tenant, "claude", confirmed["email"], %{
        "access_token" => "fresh",
        "refresh_token" => "fresh-ref"
      })

    assert reconnected["id"] == confirmed["id"]
    assert reconnected["status"] == "ok"
    refute Map.has_key?(reconnected, "outage_dismissed_epoch")
    assert reconnected["credential_revision"] != confirmed["credential_revision"]
  end

  test "recover_expired_refresh_claims and quota worker rescue expired locks without touching confirmed sign-outs or active claims",
       %{tenant: tenant} do
    now = SystemsClock.system_time(:second)

    zombie =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => now - 30,
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    confirmed =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => nil
      })

    active_claim =
      insert_subscription!(tenant, "codex", %{
        "status" => "login",
        "refresh_deadline" => now + 120
      })

    disabled_zombie =
      insert_subscription!(tenant, "codex", %{
        "status" => "login",
        "disabled" => true,
        "refresh_deadline" => now - 30
      })

    cmft_zombie =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "managed_by" => "cmft_station",
        "refresh_deadline" => now - 30
      })

    :ok = Events.subscribe_profiles(tenant)

    recovered = drain_recovery_sweep(200, 20)
    assert {tenant, zombie["id"]} in recovered
    refute {tenant, confirmed["id"]} in recovered
    refute {tenant, active_claim["id"]} in recovered
    refute {tenant, disabled_zombie["id"]} in recovered
    refute {tenant, cmft_zombie["id"]} in recovered

    settle_receive({:comma_station_profiles, :changed})

    {:ok, zombie_after} = Store.get(tenant, zombie["id"])
    assert zombie_after["status"] == "ok"
    assert is_nil(zombie_after["refresh_deadline"])
    assert Store.edition(zombie_after["version"]) == Store.edition(zombie["version"])

    {:ok, confirmed_after} = Store.get(tenant, confirmed["id"])
    assert confirmed_after["status"] == "login"
    assert is_nil(confirmed_after["refresh_deadline"])

    {:ok, active_after} = Store.get(tenant, active_claim["id"])
    assert active_after["status"] == "login"
    assert active_after["refresh_deadline"] == now + 120

    {:ok, disabled_after} = Store.get(tenant, disabled_zombie["id"])
    assert disabled_after["status"] == "login"
    assert disabled_after["refresh_deadline"] == now - 30

    {:ok, cmft_after} = Store.get(tenant, cmft_zombie["id"])
    assert cmft_after["status"] == "login"
    assert cmft_after["refresh_deadline"] == now - 30

    # Quota worker :poll advances its rolling cursor and rescues expired locks automatically.
    zombie2 =
      insert_subscription!(tenant, "codex", %{
        "status" => "login",
        "refresh_deadline" => now - 5,
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    fake_worker(fn
      %{"op" => "/quota"} -> %{"body" => %{"plan_type" => "pro"}}
      %{"op" => "/models"} -> %{"models" => []}
      _ -> %{"body" => %{}}
    end)

    state =
      Enum.reduce_while(1..20, %{timer: nil, recovery_cursor: nil}, fn _step, st ->
        {:noreply, next_st} = SubscriptionQuotaWorker.handle_info(:poll, st)

        case Store.get(tenant, zombie2["id"]) do
          {:ok, %{"status" => "ok"}} -> {:halt, next_st}
          _ -> {:cont, next_st}
        end
      end)

    assert is_map(state)
    {:ok, zombie2_after} = Store.get(tenant, zombie2["id"])
    assert zombie2_after["status"] == "ok"
    assert is_nil(zombie2_after["refresh_deadline"])
  end

  test "recover_expired_refresh_claims cursor advances on 0-hit pages, rescues sparse hits across pages, wraps, and keeps PK scan bounded" do
    now = SystemsClock.system_time(:second)
    # Clean table for deterministic multi-page cursor and EXPLAIN bounds verification.
    {:ok, _} = Store.query("DELETE FROM subscription_accounts", [])

    # Insert 64 rows in strict PK order:
    # - 01..06: healthy (page 1 has 0 hits)
    # - 07: expired lock (page 2 sparse hit)
    # - 08..18: healthy + confirmed sign-out (12) + active claim (14)
    # - 19: expired lock (page 4 sparse hit)
    # - 20..64: healthy (total 64 >> page_size 5)
    tenant = "tnt_cursor_bound_01"

    rows =
      for idx <- 1..64 do
        id = "acc_" <> String.pad_leading(Integer.to_string(idx), 3, "0")

        extra =
          case idx do
            7 -> %{"id" => id, "status" => "login", "refresh_deadline" => now - 60}
            12 -> %{"id" => id, "status" => "login", "refresh_deadline" => nil}
            14 -> %{"id" => id, "status" => "login", "refresh_deadline" => now + 600}
            19 -> %{"id" => id, "status" => "login", "refresh_deadline" => now - 30}
            _ -> %{"id" => id, "status" => "ok"}
          end

        insert_subscription!(tenant, "claude", extra)
      end

    assert length(rows) == 64

    # Before recovering any rows, run EXPLAIN (ANALYZE, FORMAT JSON) inside rolled-back
    # transactions for BOTH a zero-hit page (cursor=nil -> acc_001..005) AND a sparse-hit
    # page (cursor=acc_005 -> acc_006..010 containing unrecovered expired acc_007).
    # Verify:
    #   1) page CTE uses subscription_accounts_pkey (no Seq Scan anywhere)
    #   2) (Actual Rows + Rows Removed by Filter) * Actual Loops <= page_size (5)
    for {label, cursor} <- [{:zero_hit, nil}, {:sparse_hit, {tenant, "acc_005"}}] do
      {sql, params} = Store.recover_expired_refresh_claims_query(cursor, 5, now, 2, "explain")

      {:error, {:explain_plan, plan_json}} =
        SalixStore.Repo.transaction(fn ->
          {:ok, %{rows: [[plan]]}} =
            Store.query("EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params)

          SalixStore.Repo.rollback({:explain_plan, plan})
        end)

      plan_root = plan_json |> List.first() |> Map.fetch!("Plan")
      table_scans = collect_relation_scans(plan_root, "subscription_accounts")
      assert table_scans != []

      refute Enum.any?(table_scans, &(&1["Node Type"] == "Seq Scan")),
             "unexpected Seq Scan on subscription_accounts for #{label}: #{inspect(table_scans)}"

      assert Enum.any?(table_scans, &(&1["Index Name"] == "subscription_accounts_pkey")),
             "expected subscription_accounts_pkey scan for #{label}: #{inspect(table_scans)}"

      page_cte = find_subplan(plan_root, "CTE page")
      assert is_map(page_cte), "expected CTE page node in plan for #{label}"
      page_scans = collect_relation_scans(page_cte, "subscription_accounts")
      assert page_scans != []
      assert Enum.all?(page_scans, &(&1["Index Name"] == "subscription_accounts_pkey"))

      page_examined = Enum.sum(Enum.map(page_scans, &scan_examined_rows/1))

      assert page_examined <= 5,
             "expected bounded CTE page scan <= 5 examined rows for #{label}, got #{page_examined}: #{inspect(page_scans)}"

      if label == :zero_hit do
        total_examined = Enum.sum(Enum.map(table_scans, &scan_examined_rows/1))

        assert total_examined <= 5,
               "expected total examined rows <= 5 on zero-hit page, got #{total_examined}: #{inspect(table_scans)}"
      end
    end

    # Page 1: 0 expired hits, yet cursor MUST advance past the first 5 rows.
    assert {:ok, %{recovered: [], next_cursor: {^tenant, "acc_005"} = cursor1, scanned: 5}} =
             Store.recover_expired_refresh_claims(nil, 5, 2)

    # Walk remaining pages until wrap-around (next_cursor == nil).
    {recovered, steps} =
      Enum.reduce_while(1..20, {[], cursor1}, fn step, {acc, cur} ->
        assert {:ok, %{recovered: page_rec, next_cursor: next}} =
                 Store.recover_expired_refresh_claims(cur, 5, 2)

        acc = acc ++ page_rec
        if is_nil(next), do: {:halt, {acc, step}}, else: {:cont, {acc, next}}
      end)

    assert steps <= 15
    assert Enum.sort(recovered) == [{tenant, "acc_007"}, {tenant, "acc_019"}]

    # Confirmed sign-out (acc_012) and active claim (acc_014) remain untouched.
    assert {:ok, %{"status" => "login", "refresh_deadline" => nil}} = Store.get(tenant, "acc_012")
    assert {:ok, %{"status" => "login", "refresh_deadline" => d}} = Store.get(tenant, "acc_014")
    assert d == now + 600
  end

  test "AccountPool.refresh via quota recovers expired refresh claims, keeps transient failures ok, and rejects active or confirmed rows",
       %{tenant: tenant} do
    now = SystemsClock.system_time(:second)
    parent = SystemsRuntime.Proc.self()

    # 1) Expired refresh claim succeeds on refresh -> back to status ok.
    expired_ok =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => now - 10,
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    fake_worker(fn
      %{"op" => "/prepare"} ->
        SystemsRuntime.Proc.send(parent, :prepare_ok_called)

        %{
          "credentials" => %{
            "access_token" => "rotated-1",
            "refresh_token" => "ref-1",
            "expired" => "2099-01-01T00:00:00Z"
          },
          "email" => expired_ok["email"]
        }

      %{"op" => "/quota"} ->
        %{
          "body" => %{
            "seven_day" => %{"utilization" => 10, "resets_at" => "2099-01-08T00:00:00Z"}
          }
        }
    end)

    assert {:ok, %{"status" => "active"}} = AccountPool.quota(tenant, expired_ok["id"])
    settle_receive(:prepare_ok_called)

    {:ok, saved_ok} = Store.get(tenant, expired_ok["id"])
    assert saved_ok["status"] == "ok"
    assert is_nil(saved_ok["refresh_deadline"])

    # 2) Expired refresh claim hitting a transient /prepare 503 releases back to "ok" (never confirmed sign-out).
    expired_transient =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => now - 10
      })

    fake_worker(fn
      %{"op" => "/prepare"} -> {:error, 503, "upstream_unavailable"}
    end)

    assert {:error, :unavailable} = AccountPool.quota(tenant, expired_transient["id"])
    {:ok, saved_transient} = Store.get(tenant, expired_transient["id"])
    assert saved_transient["status"] == "ok"
    assert is_nil(saved_transient["refresh_deadline"])

    # 3) Active in-flight refresh claim and confirmed signed-out row are never preempted.
    in_flight =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => now + 60
      })

    confirmed =
      insert_subscription!(tenant, "claude", %{
        "status" => "login",
        "refresh_deadline" => nil
      })

    assert {:error, :authorization_unavailable} = AccountPool.quota(tenant, in_flight["id"])
    assert {:error, :authorization_unavailable} = AccountPool.quota(tenant, confirmed["id"])

    {:ok, in_flight_after} = Store.get(tenant, in_flight["id"])
    assert in_flight_after["refresh_deadline"] == now + 60
  end

  test "AccountPool.fetch_quota on HTTP 401 forces refresh to confirm revocation or recover rotated token, while 502 never forces refresh",
       %{tenant: tenant} do
    parent = SystemsRuntime.Proc.self()

    # Case A: /quota 401 + forced /prepare 401 -> confirmed signed-out + profiles_changed broadcast.
    revoked =
      insert_subscription!(tenant, "claude", %{
        "status" => "ok",
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    fake_worker(fn
      %{"op" => "/quota"} ->
        {:error, 401, "authorization_unavailable"}

      %{"op" => "/prepare", "body" => body} ->
        SystemsRuntime.Proc.send(parent, {:forced_prepare, body["force_refresh"]})
        {:error, 401, "authorization_unavailable"}
    end)

    :ok = Events.subscribe_profiles(tenant)

    assert {:error, :authorization_unavailable} = AccountPool.quota(tenant, revoked["id"])
    settle_receive({:forced_prepare, true})
    settle_receive({:comma_station_profiles, :changed})

    {:ok, revoked_after} = Store.get(tenant, revoked["id"])
    assert revoked_after["status"] == "login"
    assert is_nil(revoked_after["refresh_deadline"])

    # Case B: /quota 401 + forced /prepare succeeds -> retries /quota once and updates quota.
    rotatable =
      insert_subscription!(tenant, "codex", %{
        "status" => "ok",
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    fake_worker(fn
      %{"op" => "/quota", "body" => %{"credentials" => %{"access_token" => "tok"}}} ->
        {:error, 401, "authorization_unavailable"}

      %{"op" => "/prepare", "body" => %{"force_refresh" => true}} ->
        %{
          "credentials" => %{
            "access_token" => "rotated-tok",
            "refresh_token" => "rotated-ref",
            "expired" => "2099-01-01T00:00:00Z"
          },
          "email" => rotatable["email"]
        }

      %{"op" => "/quota", "body" => %{"credentials" => %{"access_token" => "rotated-tok"}}} ->
        %{"body" => %{"plan_type" => "pro"}}
    end)

    assert {:ok, %{"status" => "active"}} = AccountPool.quota(tenant, rotatable["id"])
    {:ok, rotated_after} = Store.get(tenant, rotatable["id"])
    assert rotated_after["status"] == "ok"
    assert is_map(rotated_after["quota"])

    # Case C: /quota 502 (transient upstream error) MUST NOT force refresh.
    transient =
      insert_subscription!(tenant, "claude", %{
        "status" => "ok",
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    fake_worker(fn
      %{"op" => "/quota"} ->
        {:error, 502, "quota_unavailable"}

      %{"op" => "/prepare"} ->
        SystemsRuntime.Proc.send(parent, :unexpected_forced_prepare)
        {:error, 502, "prepare_failed"}
    end)

    assert {:error, :unavailable} = AccountPool.quota(tenant, transient["id"])
    refute_received :unexpected_forced_prepare
    {:ok, transient_after} = Store.get(tenant, transient["id"])
    assert transient_after["status"] == "ok"
  end

  test "late 401 refresh settling after refresh_deadline still broadcasts profiles_changed once, and never overwrites a recovered row",
       %{tenant: tenant} do
    now = SystemsClock.system_time(:second)

    late_revoked =
      insert_subscription!(tenant, "claude", %{
        "status" => "ok",
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    raced =
      insert_subscription!(tenant, "claude", %{
        "status" => "ok",
        "prepared" => true,
        "expires_at" => "2099-01-01T00:00:00Z"
      })

    :ok = Events.subscribe_profiles(tenant)

    # Subcase 1: claim row with 10s deadline (routine refresh -> 0 broadcasts).
    {:ok, claimed} =
      Store.update_background(
        tenant,
        Map.merge(late_revoked, %{"status" => "login", "refresh_deadline" => now + 10}),
        late_revoked["version"]
      )

    refute_received {:comma_station_profiles, :changed}

    # Advance virtual clock past the 10s deadline before the late 401 settles
    # (no reaper has run yet): station_effective_status is already "login",
    # yet transitioning to confirmed signed-out (refresh_deadline: nil) MUST
    # still emit exactly one profiles_changed broadcast.
    SystemsClock.advance(15_000)

    still_claimed? = fn current ->
      current["status"] == "login" and
        current["refresh_deadline"] == claimed["refresh_deadline"] and
        current["credential_revision"] == claimed["credential_revision"]
    end

    assert {:ok, after_late} =
             Store.apply_background(
               tenant,
               late_revoked["id"],
               still_claimed?,
               &Map.merge(&1, %{"status" => "login", "refresh_deadline" => nil})
             )

    assert after_late["status"] == "login"
    assert is_nil(after_late["refresh_deadline"])
    settle_receive({:comma_station_profiles, :changed})
    refute_received {:comma_station_profiles, :changed}

    # A redundant write on an already confirmed signed-out row emits 0 broadcasts.
    assert {:ok, _} =
             Store.apply_background(
               tenant,
               late_revoked["id"],
               fn current ->
                 current["status"] == "login" and is_nil(current["refresh_deadline"])
               end,
               &Map.put(&1, "outage_dismissed_epoch", "epoch-check")
             )

    refute_received {:comma_station_profiles, :changed}

    # Subcase 2: if recovery already rescued the expired claim before the late 401 settles,
    # the stale 401 returns :conflict and MUST NOT overwrite the recovered "ok" row.
    now2 = SystemsClock.system_time(:second)

    {:ok, raced_claim} =
      Store.update_background(
        tenant,
        Map.merge(raced, %{"status" => "login", "refresh_deadline" => now2 + 10}),
        raced["version"]
      )

    refute_received {:comma_station_profiles, :changed}

    SystemsClock.advance(15_000)
    recovered = drain_recovery_sweep(200, 20)
    assert {tenant, raced["id"]} in recovered
    settle_receive({:comma_station_profiles, :changed})

    raced_still_claimed? = fn current ->
      current["status"] == "login" and
        current["refresh_deadline"] == raced_claim["refresh_deadline"] and
        current["credential_revision"] == raced_claim["credential_revision"]
    end

    assert {:error, :conflict} =
             Store.apply_background(
               tenant,
               raced["id"],
               raced_still_claimed?,
               &Map.merge(&1, %{"status" => "login", "refresh_deadline" => nil})
             )

    refute_received {:comma_station_profiles, :changed}

    {:ok, raced_after} = Store.get(tenant, raced["id"])
    assert raced_after["status"] == "ok"
    assert is_nil(raced_after["refresh_deadline"])
  end

  test "effective_subscription_for_model?/2 excludes cmft_station accounts and aligns with plan_serves?/2 including listed_only",
       %{tenant: tenant} do
    _cmft_only =
      insert_subscription!(tenant, "claude", %{
        "status" => "ok",
        "managed_by" => "cmft_station"
      })

    refute AccountPool.effective_subscription_for_model?(tenant, "claude-sonnet-5-5")

    _cloud_ok =
      insert_subscription!(tenant, "claude", %{
        "status" => "ok"
      })

    assert AccountPool.effective_subscription_for_model?(tenant, "claude-sonnet-5-5")

    # Codex listed_only model (gpt-5.4): an account without "gpt-5.4" in `models`
    # must NOT count as serving it, whereas an account listing it does.
    _codex_unlisted =
      insert_subscription!(tenant, "codex", %{
        "status" => "ok",
        "models" => ["gpt-5.3-codex"]
      })

    refute AccountPool.effective_subscription_for_model?(tenant, "gpt-5.4")

    _codex_listed =
      insert_subscription!(tenant, "codex", %{
        "status" => "ok",
        "models" => ["gpt-5.4"]
      })

    assert AccountPool.effective_subscription_for_model?(tenant, "gpt-5.4")
  end

  defp drain_recovery_sweep(page_size, limit) do
    Enum.reduce_while(1..50, {[], nil}, fn _step, {acc, cursor} ->
      assert {:ok, %{recovered: page_rec, next_cursor: next}} =
               Store.recover_expired_refresh_claims(cursor, page_size, limit)

      acc = acc ++ page_rec
      if is_nil(next), do: {:halt, acc}, else: {:cont, {acc, next}}
    end)
  end

  defp collect_relation_scans(plan, relation) when is_map(plan) do
    self_match = if plan["Relation Name"] == relation, do: [plan], else: []

    child_matches =
      plan
      |> Map.get("Plans", [])
      |> Enum.flat_map(&collect_relation_scans(&1, relation))

    self_match ++ child_matches
  end

  defp collect_relation_scans(_, _), do: []

  defp find_subplan(plan, name) when is_map(plan) do
    if plan["Subplan Name"] == name do
      plan
    else
      plan
      |> Map.get("Plans", [])
      |> Enum.find_value(&find_subplan(&1, name))
    end
  end

  defp find_subplan(_, _), do: nil

  defp scan_examined_rows(scan) when is_map(scan) do
    actual_rows = scan["Actual Rows"] || 0
    removed = scan["Rows Removed by Filter"] || 0
    loops = scan["Actual Loops"] || 0
    (actual_rows + removed) * loops
  end

  defp fake_worker(fun) do
    pid =
      start_supervised!({FakeWorker, fun},
        id: {FakeWorker, SystemsRuntime.Proc.unique_integer([:positive])}
      )

    SystemsRuntime.put_env(:salix_agent, :subscription_worker, pid)
    pid
  end

  defp insert_subscription!(tenant, source, extra) do
    id = Map.get(extra, "id") || Store.id()

    {:ok, cipher} =
      Store.seal(tenant, id, %{"access_token" => "tok", "refresh_token" => "ref"})

    {:ok, record} =
      Store.create(
        tenant,
        Map.merge(
          %{
            "id" => id,
            "credential" => "subscription",
            "source" => source,
            "email" => "lin-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com",
            "disabled" => false,
            "status" => "ok",
            "credential_revision" => Store.id(),
            "credentials" => cipher,
            "prepared" => false,
            "disabled_models" => []
          },
          extra
        )
      )

    record
  end
end
