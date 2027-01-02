defmodule SalixIM.PhotonDeliveryGuardTest do
  use SystemsClock.Case, async: false

  alias SalixIM.PhotonDeliveryGuard

  setup do
    SystemsClock.manual(epoch: ~U[2026-12-31 12:00:00Z])
    on_exit(&SystemsClock.reset/0)

    url =
      SystemsRuntime.get_env(:comma_core, :task_share_rate_limit_redis_url) ||
        SystemsRuntime.fetch_env!(:salix_web, :site_rate_limit_redis_url)

    conn_a = start_supervised!({Redix, {url, [sync_connect: true]}}, id: :guard_pod_a)
    conn_b = start_supervised!({Redix, {url, [sync_connect: true]}}, id: :guard_pod_b)

    previous =
      for key <- [:imessage_photon, :imessage_photon_guard, :photon_delivery_guard_redis],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    project_id = "pho_prj_guard_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    space_a = "pho_spc_a_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    space_b = "pho_spc_b_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SystemsRuntime.put_env(:salix_im, :imessage_photon,
      enabled: true,
      project_id: project_id,
      api_key: "pho_sk_test",
      webhook_secret: "whsec_" <> Base.encode64("guard test secret")
    )

    SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, conn_a)
    SystemsRuntime.delete_env(:salix_im, :imessage_photon_guard)

    on_exit(fn ->
      # ExUnit stops supervised children before on_exit; open a dedicated cleanup connection.
      case Redix.start_link(url, sync_connect: true) do
        {:ok, cleanup_conn} ->
          try do
            SystemsRuntime.put_env(:salix_im, :imessage_photon,
              enabled: true,
              project_id: project_id,
              api_key: "pho_sk_test",
              webhook_secret: "whsec_" <> Base.encode64("guard test secret")
            )

            SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, cleanup_conn)
            PhotonDeliveryGuard.reset(space_a)
            PhotonDeliveryGuard.reset(space_b)
          after
            Redix.stop(cleanup_conn)
          end

        _ ->
          :ok
      end

      for {key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(:salix_im, key),
          else: SystemsRuntime.put_env(:salix_im, key, value)
      end
    end)

    %{conn_a: conn_a, conn_b: conn_b, space_a: space_a, space_b: space_b}
  end

  test "opens tiered 30m -> 2h -> 6h cooldown across pods, isolates spaces, and resets on inbound",
       %{conn_a: conn_a, conn_b: conn_b, space_a: space_a, space_b: space_b} do
    # 2 distinct 502 failures do not pause the space; duplicate message_id does not double-count.
    assert {:recorded, 1} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "msg-1"))

    assert {:ignored, :duplicate} =
             PhotonDeliveryGuard.record_failure(failed_info(space_a, "msg-1"))

    assert {:recorded, 2} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "msg-2"))
    assert :ok = PhotonDeliveryGuard.check_send(space_a)

    # 3rd distinct failure trips Tier 1 (30m).
    assert {:opened, 1, 1800} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "msg-3"))

    # Additional in-flight failures during cooldown do not prematurely escalate tier.
    assert {:ignored, :already_open} =
             PhotonDeliveryGuard.record_failure(failed_info(space_a, "msg-4"))

    assert {:ignored, :already_open} =
             PhotonDeliveryGuard.record_failure(failed_info(space_a, "msg-5"))

    # Another pod sees the exact pause immediately while another space stays unaffected.
    SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, conn_b)

    assert {:error,
            %{
              "code" => "imessage_delivery_paused",
              "delivery_status" => "not_sent",
              "retryable" => false,
              "cooldown_tier" => 1,
              "retry_after_seconds" => retry_s
            }} = PhotonDeliveryGuard.admit_send(space_a, "send-blocked-1")

    assert retry_s in 1799..1800

    assert {:ok, {:admitted, "send-other-space", _}} =
             PhotonDeliveryGuard.admit_send(space_b, "send-other-space")

    # Still paused 1s before cooldown expiry; allowed at expiry.
    SystemsClock.advance(29 * 60 * 1_000 + 59_000)

    assert {:error, %{"code" => "imessage_delivery_paused", "retry_after_seconds" => 1}} =
             PhotonDeliveryGuard.check_send(space_a)

    SystemsClock.advance(1_000)
    assert :ok = PhotonDeliveryGuard.check_send(space_a)

    # Even 5 seconds BEFORE cooldown expiry is rejected as stale (no 10s skew loophole).
    pre_cooldown_ms = SystemsClock.system_time(:millisecond) - 5_000

    assert {:ignored, :stale_before_cooldown} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "msg-late-5s-before-expiry", created_at_ms: pre_cooldown_ms)
             )

    assert :ok = PhotonDeliveryGuard.check_send(space_a)

    # A fresh post-cooldown failure escalates to Tier 2 (2h = 7200s).
    SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, conn_a)
    probe_created_ms = SystemsClock.system_time(:millisecond)

    assert {:opened, 2, 7200} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "msg-probe-2", created_at_ms: probe_created_ms)
             )

    assert {:error, %{"code" => "imessage_delivery_paused", "cooldown_tier" => 2}} =
             PhotonDeliveryGuard.check_send(space_a)

    # After Tier 2 expires, another failed send escalates to Tier 3 (6h = 21600s) and caps there.
    SystemsClock.advance(2 * 60 * 60 * 1_000)
    probe_3_ms = SystemsClock.system_time(:millisecond)

    assert {:opened, 3, 21600} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "msg-probe-3", created_at_ms: probe_3_ms)
             )

    SystemsClock.advance(6 * 60 * 60 * 1_000)
    probe_4_ms = SystemsClock.system_time(:millisecond)

    assert {:opened, 3, 21600} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "msg-probe-4", created_at_ms: probe_4_ms)
             )

    # Any verified inbound message on Pod A immediately clears Tier 3 pause for Pod B.
    inbound_ms = SystemsClock.system_time(:millisecond)

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_id: "in-reset-1",
               created_at_ms: inbound_ms
             )

    SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, conn_b)

    assert {:ok, {:admitted, "send-after-inbound", _}} =
             PhotonDeliveryGuard.admit_send(space_a, "send-after-inbound")

    # Even 5 seconds BEFORE the inbound timestamp is rejected as stale (no 10s skew loophole).
    assert {:ignored, :stale_before_inbound} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "msg-5s-before-inbound", created_at_ms: inbound_ms - 5_000)
             )

    # A failure created AFTER the inbound timestamp counts cleanly toward a fresh Tier 0 threshold.
    assert {:recorded, 1} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "msg-fresh-1", created_at_ms: inbound_ms + 1_000)
             )

    assert :ok = PhotonDeliveryGuard.check_send(space_a)
  end

  test "ignores auxiliary, non-delivery 4xx/600+, missing createdAt, blank IDs, and stale >2h floods without evicting live seen IDs",
       %{space_a: space_a} do
    now_ms = SystemsClock.system_time(:millisecond)

    for info <- [
          %{
            space_id: space_a,
            message_id: "aux-1",
            content_type: "typing",
            failure_status: 502,
            created_at_ms: now_ms
          },
          %{
            space_id: space_a,
            message_id: "aux-2",
            content_type: "space.typing.update",
            failure_status: 502,
            created_at_ms: now_ms
          },
          %{
            space_id: space_a,
            message_id: "aux-3",
            content_type: "profile",
            failure_code: "MESSAGE_DELIVERY_FAILED",
            created_at_ms: now_ms
          },
          %{
            space_id: space_a,
            message_id: "sms-422-1",
            content_type: "text",
            failure_status: 422,
            failure_code: "MESSAGE_TYPE_UNSUPPORTED",
            created_at_ms: now_ms
          },
          %{
            space_id: space_a,
            message_id: "status-600",
            content_type: "text",
            failure_status: 600,
            failure_code: "UNKNOWN_VENDOR_CODE",
            created_at_ms: now_ms
          },
          %{
            space_id: space_a,
            message_id: "   ",
            content_type: "text",
            failure_status: 502,
            failure_code: "MESSAGE_DELIVERY_FAILED",
            created_at_ms: now_ms
          },
          %{
            space_id: space_a,
            message_id: "no-created-at",
            content_type: "text",
            failure_status: 502,
            failure_code: "MESSAGE_DELIVERY_FAILED",
            created_at_ms: nil
          }
        ] do
      refute PhotonDeliveryGuard.delivery_failure?(info)
      assert :ok = PhotonDeliveryGuard.record_failure(info)
    end

    # Record 1 live failure, then flood 150 stale (>2h old) webhooks: live ID must remain deduplicated.
    assert {:recorded, 1} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "live-1"))
    very_old_ms = now_ms - 11 * 60 * 60 * 1_000

    for i <- 1..150 do
      assert {:ignored, :stale_message} =
               PhotonDeliveryGuard.record_failure(
                 failed_info(space_a, "ancient-#{i}", created_at_ms: very_old_ms)
               )
    end

    assert {:ignored, :duplicate} =
             PhotonDeliveryGuard.record_failure(failed_info(space_a, "live-1"))

    assert :ok = PhotonDeliveryGuard.check_send(space_a)

    # 429 rate-limit failures DO count as delivery failures (2 more reaches threshold 3).
    for i <- 1..2 do
      info = %{
        space_id: space_a,
        message_id: "rl-#{i}",
        content_type: "text",
        failure_status: 429,
        failure_code: "RATE_LIMITED",
        created_at_ms: now_ms
      }

      assert PhotonDeliveryGuard.delivery_failure?(info)
      PhotonDeliveryGuard.record_failure(info)
    end

    assert {:error, %{"code" => "imessage_delivery_paused", "cooldown_tier" => 1}} =
             PhotonDeliveryGuard.check_send(space_a)
  end

  test "decays tier after 6h quiet period post-cooldown and expires failures outside 2h window",
       %{space_a: space_a} do
    # 2 failures spaced >2h apart never accumulate to 3.
    assert {:recorded, 1} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "w-1"))
    assert {:recorded, 2} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "w-2"))
    SystemsClock.advance(2 * 60 * 60 * 1_000 + 1_000)
    assert {:recorded, 1} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "w-3"))
    assert :ok = PhotonDeliveryGuard.check_send(space_a)

    # Trip Tier 1, let 30m cooldown + >6h quiet period pass, then 1 failure starts fresh at Tier 0.
    assert {:recorded, 2} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "w-4"))
    assert {:opened, 1, 1800} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "w-5"))

    SystemsClock.advance(30 * 60 * 1_000 + 6 * 60 * 60 * 1_000 + 1_000)
    assert {:recorded, 1} = PhotonDeliveryGuard.record_failure(failed_info(space_a, "w-6"))
    assert :ok = PhotonDeliveryGuard.check_send(space_a)
  end

  test "caps unanswered sends, keeps existing keys at limit, protects release ownership, and deduplicates burst inbound resets",
       %{conn_a: conn_a, conn_b: conn_b, space_a: space_a, space_b: space_b} do
    reservations =
      for i <- 1..20 do
        key = "out-#{i}"

        assert {:ok, {:admitted, ^key, _owner} = res} =
                 PhotonDeliveryGuard.admit_send(space_a, key)

        SystemsClock.advance(1_000)
        res
      end

    # Retrying an already-admitted idempotency key (e.g. 19th send's resend_token) succeeds as :existing
    # without extending its timestamp or exceeding the cap, and marks the slot shared so even the
    # original creator cannot release it.
    res_19 = Enum.at(reservations, 18)
    res_20 = Enum.at(reservations, 19)
    assert {:ok, {:existing, "out-19"}} = PhotonDeliveryGuard.admit_send(space_a, "out-19")
    assert :ok = PhotonDeliveryGuard.release_send(space_a, {:existing, "out-19"})
    assert :ok = PhotonDeliveryGuard.release_send(space_a, res_19)

    # 21st new unanswered send is still rejected locally; space_b is unaffected.
    assert {:error,
            %{
              "code" => "imessage_outbound_rate_limited",
              "delivery_status" => "not_sent",
              "retryable" => false,
              "unanswered_limit" => 20,
              "retry_after_seconds" => retry_s
            }} = PhotonDeliveryGuard.admit_send(space_a, "out-21")

    assert retry_s in 3579..3581

    assert {:ok, {:admitted, "other-out-1", _}} =
             PhotonDeliveryGuard.admit_send(space_b, "other-out-1")

    # Releasing an unshared newly admitted slot frees that exact slot immediately.
    assert :ok = PhotonDeliveryGuard.release_send(space_a, res_20)
    assert {:ok, {:admitted, "out-21", _}} = PhotonDeliveryGuard.admit_send(space_a, "out-21")

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(space_a, "out-22")

    # Advancing past the oldest entry's 1h window opens exactly 1 slot.
    SystemsClock.advance(3_580_000)
    assert {:ok, {:admitted, "out-22", _}} = PhotonDeliveryGuard.admit_send(space_a, "out-22")

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(space_a, "out-23")

    # Inbound burst records every underlying Photon message ID and resets the window to 0.
    inbound_t1 = SystemsClock.system_time(:millisecond)

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["in-a", "in-b"],
               created_at_ms: inbound_t1
             )

    # Admit 2 sends after the burst; replaying the burst, its last message alone, or an older
    # pre-bind message must NOT erase those sends.
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 2)
    assert {:ok, {:admitted, "post-1", _}} = PhotonDeliveryGuard.admit_send(space_a, "post-1")
    assert {:ok, {:admitted, "post-2", _}} = PhotonDeliveryGuard.admit_send(space_a, "post-2")

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["in-a", "in-b"],
               created_at_ms: inbound_t1
             )

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["in-b"],
               created_at_ms: inbound_t1
             )

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_id: "in-old-prebind",
               created_at_ms: inbound_t1 - 60_000
             )

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(space_a, "post-3")

    # A distinct new message with the exact same timestamp DOES reset the window immediately.
    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["in-c"],
               created_at_ms: inbound_t1
             )

    # Ownership token prevents a late release from deleting a post-reset reservation of the same key.
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)

    assert {:ok, {:admitted, "same-k", owner_old} = old_res} =
             PhotonDeliveryGuard.admit_send(space_a, "same-k", redis: conn_a)

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["in-d"],
               created_at_ms: inbound_t1 + 1_000,
               redis: conn_a
             )

    assert {:ok, {:admitted, "same-k", owner_new}} =
             PhotonDeliveryGuard.admit_send(space_a, "same-k", redis: conn_b)

    assert owner_old != owner_new
    assert :ok = PhotonDeliveryGuard.release_send(space_a, old_res, redis: conn_a)

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(space_a, "other-k", redis: conn_b)
  end

  test "watermark inbound deduplication keeps latest-millisecond IDs beyond 64 messages and blocks replays while paused or capped",
       %{space_a: space_a} do
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)
    t_wm = SystemsClock.system_time(:millisecond) + 10_000

    # Even if a caller passes 70 tied IDs without pre-filtering, the tail (including 65..70) is preserved.
    ids_70 = for i <- 1..70, do: "wm-#{i}"

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ids_70,
               created_at_ms: t_wm
             )

    # Fill cap AND open Tier 1 pause.
    assert {:ok, {:admitted, "s-1", _}} = PhotonDeliveryGuard.admit_send(space_a, "s-1")

    for i <- 1..3 do
      PhotonDeliveryGuard.record_failure(
        failed_info(space_a, "wm-fail-#{i}", created_at_ms: t_wm + i)
      )
    end

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             PhotonDeliveryGuard.check_send(space_a)

    # Replaying ID #65 or #70 alone at t_wm, or an older ID at t_wm - 1, must NOT clear the pause.
    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["wm-65"],
               created_at_ms: t_wm
             )

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["wm-70"],
               created_at_ms: t_wm
             )

    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["wm-older"],
               created_at_ms: t_wm - 1
             )

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             PhotonDeliveryGuard.check_send(space_a)

    # A brand-new ID at the exact same millisecond t_wm DOES clear both pause and cap.
    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["wm-71"],
               created_at_ms: t_wm
             )

    assert :ok = PhotonDeliveryGuard.check_send(space_a)
    assert {:ok, {:admitted, "s-2", _}} = PhotonDeliveryGuard.admit_send(space_a, "s-2")

    # Replaying wm-71 alone at t_wm must NOT reset the newly filled 1/1 cap.
    assert :ok =
             PhotonDeliveryGuard.record_inbound(space_a,
               inbound_ids: ["wm-71"],
               created_at_ms: t_wm
             )

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(space_a, "s-3")
  end

  test "revalidates reservations across pause, inbound reset, and reply-fallback rekeying", %{
    space_a: space_a
  } do
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)

    # Rekeying K -> F preserves a single slot and allows same-key retry of F at cap 1/1.
    assert {:ok, {:admitted, "k-reply", _} = reply_res} =
             PhotonDeliveryGuard.admit_send(space_a, "k-reply")

    assert {:ok, {:admitted, "k-plain", _} = plain_res} =
             PhotonDeliveryGuard.revalidate_send(space_a, reply_res, "k-plain")

    assert {:ok, {:existing, "k-plain"}} = PhotonDeliveryGuard.admit_send(space_a, "k-plain")

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(space_a, "k-extra")

    # Mid-upload inbound reset + another send taking the slot rejects revalidation cleanly.
    t1 = SystemsClock.system_time(:millisecond) + 1_000
    assert :ok = PhotonDeliveryGuard.record_inbound(space_a, inbound_id: "r-1", created_at_ms: t1)
    assert {:ok, {:admitted, "k-text", _}} = PhotonDeliveryGuard.admit_send(space_a, "k-text")

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.revalidate_send(space_a, plain_res, "k-plain")

    # Mid-upload inbound reset with open cap re-acquires 1 charge cleanly.
    t2 = t1 + 1_000
    assert :ok = PhotonDeliveryGuard.record_inbound(space_a, inbound_id: "r-2", created_at_ms: t2)

    assert {:ok, {:admitted, "k-upload", _} = upload_res} =
             PhotonDeliveryGuard.revalidate_send(space_a, plain_res, "k-upload")

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(space_a, "k-after-reacquire")

    # Mid-upload circuit-breaker pause blocks revalidation and releases our unshared slot.
    for i <- 1..3 do
      PhotonDeliveryGuard.record_failure(failed_info(space_a, "pause-#{i}", created_at_ms: t2))
    end

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             PhotonDeliveryGuard.revalidate_send(space_a, upload_res, "k-upload")
  end

  test "enforces atomic last-slot limit under concurrent admissions across two Redis connections",
       %{conn_a: conn_a, conn_b: conn_b, space_a: space_a} do
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 2)

    tasks =
      for {conn, idx} <- Enum.with_index([conn_a, conn_b, conn_a, conn_b, conn_a, conn_b], 1) do
        SystemsRuntime.Task.async(fn ->
          PhotonDeliveryGuard.admit_send(space_a, "race-#{idx}", redis: conn)
        end)
      end

    results = SystemsRuntime.Task.await_many(tasks, :infinity)
    assert Enum.count(results, &match?({:ok, {:admitted, _, _}}, &1)) == 2

    assert Enum.count(
             results,
             &match?({:error, %{"code" => "imessage_outbound_rate_limited"}}, &1)
           ) == 4
  end

  test "fails open when Redis is unconfigured, missing, or times out", %{space_a: space_a} do
    SystemsRuntime.delete_env(:salix_im, :photon_delivery_guard_redis)
    assert :ok = PhotonDeliveryGuard.record_failure(failed_info(space_a, "no-redis-1"))
    assert :ok = PhotonDeliveryGuard.check_send(space_a)
    assert {:ok, :bypassed} = PhotonDeliveryGuard.admit_send(space_a, "no-redis-send")
    assert :ok = PhotonDeliveryGuard.record_inbound(space_a, inbound_id: "no-redis-in")

    SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, :nonexistent_redis_process)
    assert {:ok, :bypassed} = PhotonDeliveryGuard.admit_send(space_a, "missing-proc-send")

    # Real Redix connected to a blackholed loopback socket hits Redix timeout -> fails open cleanly.
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    acceptor =
      SystemsRuntime.Task.async(fn ->
        case :gen_tcp.accept(listen, 2_000) do
          {:ok, sock} ->
            receive do
              :close -> :gen_tcp.close(sock)
            end

          _ ->
            :ok
        end
      end)

    on_exit(fn ->
      send(acceptor.pid, :close)
      :gen_tcp.close(listen)
    end)

    stalled =
      start_supervised!(
        %{
          id: :stalled_redis,
          start: {Redix, :start_link, [[host: "127.0.0.1", port: port, sync_connect: true]]}
        },
        restart: :temporary
      )

    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, redis_timeout_ms: 25)
    SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, stalled)
    assert {:ok, :bypassed} = PhotonDeliveryGuard.admit_send(space_a, "timeout-send")
  end

  test "recognizes OpenAPI 2026-07-01 delivery/throttling/blocking failure codes on 422", %{
    space_a: space_a
  } do
    now_ms = SystemsClock.system_time(:millisecond)

    for code <- [
          "MESSAGE_RATE_LIMITED",
          "MESSAGE_BLOCKED",
          "MESSAGE_BLOCKED_BY_CARRIER",
          "RECIPIENT_OPTED_OUT",
          "MESSAGE_EXPIRED",
          "MESSAGING_UNAVAILABLE",
          "SENDER_UNAVAILABLE"
        ] do
      assert PhotonDeliveryGuard.delivery_failure_code?(code)
    end

    refute PhotonDeliveryGuard.delivery_failure_code?("MESSAGE_TYPE_UNSUPPORTED")
    refute PhotonDeliveryGuard.delivery_failure_code?(nil)

    assert {:recorded, 1} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "carrier-1",
                 failure_status: 422,
                 failure_code: "MESSAGE_BLOCKED_BY_CARRIER",
                 created_at_ms: now_ms
               )
             )

    assert {:recorded, 2} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "rate-2",
                 failure_status: 422,
                 failure_code: "MESSAGE_RATE_LIMITED",
                 created_at_ms: now_ms
               )
             )

    assert {:opened, 1, 1800} =
             PhotonDeliveryGuard.record_failure(
               failed_info(space_a, "optout-3",
                 failure_status: 422,
                 failure_code: "RECIPIENT_OPTED_OUT",
                 created_at_ms: now_ms
               )
             )

    assert {:error, %{"code" => "imessage_delivery_paused", "cooldown_tier" => 1}} =
             PhotonDeliveryGuard.check_send(space_a)
  end

  defp failed_info(space_id, message_id, opts \\ []) do
    %{
      message_id: message_id,
      space_id: space_id,
      content_type: "text",
      failure_code: Keyword.get(opts, :failure_code, "MESSAGE_DELIVERY_FAILED"),
      failure_status: Keyword.get(opts, :failure_status, 502),
      created_at_ms: Keyword.get(opts, :created_at_ms, SystemsClock.system_time(:millisecond))
    }
  end
end
