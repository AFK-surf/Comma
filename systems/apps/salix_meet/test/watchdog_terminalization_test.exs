defmodule SalixMeet.WatchdogTerminalizationTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixMeet"]
  alias SalixMeet.{Delivery, RuntimeEvents, SlackThreadIndex, Store}
  alias SalixStore.{Keys, S3}

  @hour_s 60 * 60

  defmodule WatchdogDispatch do
    @behaviour SalixMeet.Ports.MeetingDispatch

    @impl true
    def join(_payload), do: {:error, :not_configured}

    @impl true
    def send_chat(_payload), do: {:error, :not_configured}

    @impl true
    def session_status(payload) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :watchdog_test_pid),
        {:probe, payload}
      )

      SystemsRuntime.get_env(:salix_meet, :watchdog_test_answer, {:ok, :unavailable})
    end
  end

  defmodule WatchdogCommaChat do
    def post(_group_id, _conversation_id, _agent_id, key, _text),
      do: {:ok, %{"message_id" => key}}

    def ensure_meeting_task(_group_id, _attrs), do: {:ok, nil}

    def sync_live_status(group_id, state, phase) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :watchdog_test_pid),
        {:comma_live_status, group_id, state["meeting_id"], phase}
      )

      :ok
    end

    def post_channel_reply(_group_id, _channel_origin, _agent_id, _kind, _text),
      do: {:ok, %{"sent" => true}}

    def publish_artifacts(_meeting_id, _state, _artifacts), do: {:ok, []}
  end

  setup do
    previous_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, WatchdogDispatch)
    SystemsRuntime.put_env(:salix_meet, :watchdog_test_pid, SystemsRuntime.Proc.self())

    case SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      nil -> start_supervised!(SalixStore.S3.Fake)
      _pid -> :ok
    end

    SalixStore.S3.Fake.reset()

    on_exit(fn ->
      if is_nil(previous_backend),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_backend)

      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, previous_dispatch)
      SystemsRuntime.delete_env(:salix_meet, :watchdog_test_answer)
      SystemsRuntime.delete_env(:salix_meet, :watchdog_test_pid)
    end)

    :ok
  end

  defp attach_operations! do
    handler_id = "watchdog-telemetry-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    parent = SystemsRuntime.Proc.self()

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler_id,
        [:salix, :operation, :stop],
        fn _event, _measurements, metadata, _config ->
          SystemsRuntime.Proc.send(parent, {:operation, metadata})
        end,
        nil
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler_id) end)
  end

  defp seed_stuck_meeting(opts) do
    now_s = Keyword.fetch!(opts, :now_s)
    meeting_id = "mtg-watchdog-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    state =
      %{
        "tenant_id" => "ten-watchdog",
        "group_id" => "grp-watchdog",
        "provider" => "slack",
        "connect_id" => "conn-watchdog",
        "runtime_source" => "connected_runtime",
        "status" => Keyword.get(opts, :status, "processing"),
        "join_requested_at" =>
          Keyword.get(opts, :join_requested_at, (now_s - 4 * @hour_s) * 1000),
        "joined_at" => Keyword.get(opts, :joined_at, now_s - 4 * @hour_s),
        "left_at" => Keyword.get(opts, :left_at, now_s - 3 * @hour_s)
      }
      |> Map.merge(Keyword.get(opts, :extra_state, %{}))

    state =
      if Keyword.get(opts, :thread, true) do
        slack_ref =
          Keyword.get(opts, :slack_ref, %{"channel_id" => "C1", "thread_ts" => "111.222"})

        Map.put(state, "slack_ref", slack_ref)
      else
        state
      end

    state =
      Enum.reduce(Keyword.get(opts, :drop, []), state, fn key, acc -> Map.delete(acc, key) end)

    assert {:ok, _doc, _etag} = Store.create_once(meeting_id, state: state)
    meeting_id
  end

  defp seed_duplicate_slack_meetings(now_s) do
    shadow_id = seed_stuck_meeting(now_s: now_s)
    canonical_id = "mtg-canonical-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    canonical_state = %{
      "tenant_id" => "ten-watchdog",
      "group_id" => "grp-watchdog",
      "provider" => "slack",
      "connect_id" => "conn-watchdog",
      "status" => "done",
      "slack_ref" => %{"channel_id" => "C1", "thread_ts" => "111.222"},
      "delivery" => %{
        "status" => "published",
        "published_at" => now_s - @hour_s,
        "summary_message_kind" => "summary",
        "summary_message_ts" => "111.333"
      }
    }

    assert {:ok, _doc, _etag} = Store.create_once(canonical_id, state: canonical_state)

    assert {:ok, %{"meeting_id" => ^canonical_id}} =
             SlackThreadIndex.claim(canonical_state, "C1", "111.222", canonical_id)

    {shadow_id, canonical_id, canonical_state}
  end

  defp wait_until(fun, attempts \\ 6000)

  defp wait_until(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      SystemsClock.sleep(5)
      wait_until(fun, attempts - 1)
    end
  end

  defp wait_until(_fun, 0), do: false

  defp start_paused_retirement(shadow_id, now_s, op, key) do
    retire =
      SystemsRuntime.Task.async(fn ->
        SystemsRuntime.Proc.receive do
          :retire -> Delivery.deliver_one(shadow_id, watchdog_now_s: now_s)
        end
      end)

    assert :ok = S3.Fake.set_fault_for(retire.pid, {:pause, op, key})
    SystemsRuntime.Proc.send(retire.pid, :retire)
    on_exit(fn -> if S3.Fake.paused?(), do: S3.Fake.release_pause() end)
    assert wait_until(&S3.Fake.paused?/0)
    retire
  end

  defp start_paused_reducer_read(shadow_id, canonical_id, now_s) do
    retire =
      start_paused_retirement(shadow_id, now_s, :get, Keys.meet_state(canonical_id))

    assert :ok =
             S3.Fake.set_fault_for(
               retire.pid,
               {:pause, :get, Keys.meet_state(shadow_id)}
             )

    assert :ok = S3.Fake.release_pause()
    assert wait_until(&S3.Fake.paused?/0)
    retire
  end

  # A shadow write that lands while duplicate retirement is paused must win:
  # either the runtime reports a terminal status or delivery publishes.
  @shadow_races [
    {:terminal, "a terminal runtime event racing duplicate retirement wins the shadow CAS",
     "a terminal runtime event before the first retirement reducer read is preserved",
     "a terminal race after an ambiguous-lost CAS wins the verified retry"},
    {:published, "a published summary racing duplicate retirement wins the shadow CAS",
     "a published summary before the first retirement reducer read is preserved",
     "a published race after an ambiguous-lost CAS wins the verified retry"}
  ]

  defp apply_shadow_race!(:terminal, shadow_id, now_s) do
    assert {:ok, _doc, _etag} =
             Store.update_state_retrying(shadow_id, fn state ->
               state
               |> Map.put("status", "done")
               |> Map.put("ended_at", now_s)
             end)
  end

  defp apply_shadow_race!(:published, shadow_id, now_s) do
    assert {:ok, _doc, _etag} =
             Store.update_state_retrying(shadow_id, fn state ->
               delivery =
                 Map.merge(state["delivery"] || %{}, %{
                   "status" => "published",
                   "published_at" => now_s * 1_000,
                   "summary_message_ts" => "111.999"
                 })

               Map.put(state, "delivery", delivery)
             end)
  end

  defp assert_shadow_race_won!(race, shadow_id, now_s, retire) do
    assert :ok = S3.Fake.release_pause()
    assert :skipped = settled_await(retire)
    settle_refute_receive({:probe, _payload}, 10)
    assert {:ok, shadow, _etag} = Store.get(shadow_id)

    case race do
      :terminal ->
        assert shadow["state"]["status"] == "done"
        assert shadow["state"]["ended_at"] == now_s

      :published ->
        assert shadow["state"]["status"] == "processing"
        assert shadow["state"]["delivery"]["status"] == "published"
        assert shadow["state"]["delivery"]["summary_message_ts"] == "111.999"
    end

    refute Map.has_key?(shadow["state"], "watchdog")
  end

  describe "watchdog eligibility" do
    test "the predicate demands dispatch, non-abandonment, and an expired anchor" do
      now_s = SystemsClock.system_time(:second)
      cutoff = Store.watchdog_cutoff_s()

      doc = fn state -> %{"join_requested_at" => nil, "state" => state} end

      assert :terminal = Store.watchdog_eligibility(doc.(%{"status" => "done"}), now_s, cutoff)

      assert :not_dispatched =
               Store.watchdog_eligibility(doc.(%{"status" => "processing"}), now_s, cutoff)

      assert :abandoned =
               Store.watchdog_eligibility(
                 doc.(%{
                   "status" => "provisioning",
                   "join_requested_at" => 1,
                   "calendar_autojoin_abandoned_at" => 1
                 }),
                 now_s,
                 cutoff
               )

      assert :no_anchor =
               Store.watchdog_eligibility(
                 doc.(%{"status" => "processing", "join_requested_at" => 1}),
                 now_s,
                 cutoff
               )

      assert :not_due =
               Store.watchdog_eligibility(
                 doc.(%{
                   "status" => "processing",
                   "join_requested_at" => 1,
                   "left_at" => now_s - 60
                 }),
                 now_s,
                 cutoff
               )

      assert {:eligible, _deadline} =
               Store.watchdog_eligibility(
                 doc.(%{
                   "status" => "processing",
                   "join_requested_at" => 1,
                   "left_at" => now_s - cutoff - 60
                 }),
                 now_s,
                 cutoff
               )

      # A definitely-live probe advances the anchor through last_seen_live_at.
      assert :not_due =
               Store.watchdog_eligibility(
                 doc.(%{
                   "status" => "processing",
                   "join_requested_at" => 1,
                   "left_at" => now_s - cutoff - 60,
                   "last_seen_live_at" => now_s - 60
                 }),
                 now_s,
                 cutoff
               )
    end
  end

  describe "watchdog terminalization" do
    for {race, put_name, read_name, _ambiguous_name} <- @shadow_races do
      test put_name do
        now_s = SystemsClock.system_time(:second)
        {shadow_id, _canonical_id, _canonical_state} = seed_duplicate_slack_meetings(now_s)
        retire = start_paused_retirement(shadow_id, now_s, :put, Keys.meet_state(shadow_id))

        apply_shadow_race!(unquote(race), shadow_id, now_s)
        assert_shadow_race_won!(unquote(race), shadow_id, now_s, retire)
      end

      test read_name do
        now_s = SystemsClock.system_time(:second)
        {shadow_id, canonical_id, _canonical_state} = seed_duplicate_slack_meetings(now_s)

        retire =
          start_paused_retirement(shadow_id, now_s, :get, Keys.meet_state(canonical_id))

        apply_shadow_race!(unquote(race), shadow_id, now_s)
        assert_shadow_race_won!(unquote(race), shadow_id, now_s, retire)
      end
    end

    for {race, _put_name, _read_name, ambiguous_name} <- @shadow_races do
      test ambiguous_name do
        now_s = SystemsClock.system_time(:second)
        {shadow_id, canonical_id, _canonical_state} = seed_duplicate_slack_meetings(now_s)
        key = Keys.meet_state(shadow_id)
        retire = start_paused_reducer_read(shadow_id, canonical_id, now_s)

        assert :ok = S3.Fake.set_fault_for(retire.pid, {:ambiguous_before, :put, key})
        assert :ok = S3.Fake.set_fault_for(retire.pid, {:pause, :get, key})
        assert :ok = S3.Fake.release_pause()
        assert wait_until(&S3.Fake.paused?/0)

        apply_shadow_race!(unquote(race), shadow_id, now_s)
        assert_shadow_race_won!(unquote(race), shadow_id, now_s, retire)
      end
    end

    test "an unreachable runtime past the cutoff is terminalized as runtime_lost" do
      attach_operations!()
      now_s = SystemsClock.system_time(:second)
      meeting_id = seed_stuck_meeting(now_s: now_s)

      assert {:ok, %{"meeting_id" => ^meeting_id}} =
               SlackThreadIndex.claim(
                 %{
                   "tenant_id" => "ten-watchdog",
                   "group_id" => "grp-watchdog",
                   "connect_id" => "conn-watchdog"
                 },
                 "C1",
                 "111.222",
                 meeting_id
               )

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :unavailable})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :watchdog_terminalized = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)
        end)

      assert log =~ "meeting watchdog terminalized"
      settle_receive({:probe, %{"meeting_id" => ^meeting_id, "group_id" => "grp-watchdog"}})

      settle_receive(
        {:operation, %{component: "salix_meet", operation: "meeting_watchdog", outcome: "ok"}}
      )

      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "failed"
      assert doc["state"]["watchdog"]["reason"] == "runtime_lost"
      assert doc["state"]["error"] =~ "runtime lost"
      # A provider thread exists, so the delivery stays claimable for the
      # incomplete-record notice.
      refute doc["state"]["delivery"]["status"] == "failed_terminal"

      # The PR2 terminal valve keeps the verdict: a late done event cannot
      # resurrect the meeting or smuggle in a late summary.
      late = %{
        "type" => "meeting_runtime_update",
        "meeting_id" => meeting_id,
        "status" => "done",
        "summary" => %{"title" => "Late", "action_items" => []}
      }

      assert {:ok, prepared} = RuntimeEvents.prepare(%{}, late)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = RuntimeEvents.apply(prepared, "watchdog-late-done")
      end)

      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "failed"
      assert doc["state"]["late_runtime_status"]["status"] == "done"
    end

    test "a definitely-live runtime extends the anchor instead of terminalizing" do
      now_s = SystemsClock.system_time(:second)
      meeting_id = seed_stuck_meeting(now_s: now_s)
      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :live})

      assert :skipped = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)
      settle_receive({:probe, %{"meeting_id" => ^meeting_id}})
      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "processing"
      assert doc["state"]["last_seen_live_at"] == now_s

      # The advanced anchor throttles the probe: the next sweep at the same
      # instant is not eligible and asks the runtime nothing.
      assert :skipped = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)
      settle_refute_receive({:probe, _payload}, 10)
    end

    test "a stale stolen probe cannot decide with its old generation" do
      now_s = SystemsClock.system_time(:second)
      t0 = SystemsClock.system_time(:millisecond)
      meeting_id = seed_stuck_meeting(now_s: now_s)

      assert {:ok, gen_a} =
               Store.claim_watchdog_probe(meeting_id, "node-a", now: t0, now_s: now_s)

      # A fresh claim is not stealable...
      assert {:error, :probe_held} =
               Store.claim_watchdog_probe(meeting_id, "node-b", now: t0 + 1_000, now_s: now_s)

      # ...but a crashed holder's claim is, after the probe TTL.
      assert {:ok, gen_b} =
               Store.claim_watchdog_probe(meeting_id, "node-b", now: t0 + 61_000, now_s: now_s)

      # The stale holder's late answers lose the generation fence, in both
      # directions.
      assert {:error, :fenced} = Store.refresh_runtime_liveness(meeting_id, now_s, gen_a)

      assert {:error, :fenced} =
               Store.mark_runtime_lost(meeting_id, now_s: now_s, generation: gen_a)

      # The current holder still decides.
      assert {:ok, _doc, _etag} =
               Store.mark_runtime_lost(meeting_id, now_s: now_s, generation: gen_b)

      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "failed"
      refute Map.has_key?(doc["state"], "watchdog_probe")
    end
  end

  describe "bounded retry convergence" do
  end

  describe "native runtime rolling-restart liveness convergence" do
    defp seed_native_dispatched_meeting(opts) do
      now_s = Keyword.fetch!(opts, :now_s)
      meeting_id = "mtg-native-live-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      meet_url = Keyword.get(opts, :meet_url, "https://meet.google.com/abc-defg-hij")
      captions = Keyword.get(opts, :captions, [])

      state =
        %{
          "meeting_id" => meeting_id,
          "tenant_id" => "ten-native",
          "group_id" => Keyword.get(opts, :group_id, "grp-native"),
          "provider" => "slack",
          "connect_id" => "conn-native",
          "meet_url" => meet_url,
          "runtime_source" => "native_runtime",
          "native_node" => "old-pod@10.0.0.1",
          "status" => "active",
          "join_requested_at" => (now_s - 300) * 1_000,
          "joined_at" => now_s - 290,
          "join_dispatch" => %{"status" => "dispatched", "attempt_count" => 1},
          "slack_ref" => %{"channel_id" => "C1", "thread_ts" => "222.333"},
          "captions" => captions
        }
        |> Map.merge(Keyword.get(opts, :extra_state, %{}))

      assert {:ok, _doc, _etag} = Store.create_once(meeting_id, state: state)
      meeting_id
    end

    test "lost native_runtime with >100 captions converges immediately on :none to done, unblocks rejoin, and rejects late callbacks" do
      now_s = SystemsClock.system_time(:second)
      group_id = "grp-native-done-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      meet_url = "https://meet.google.com/rst-uvwx-yza"

      captions =
        for i <- 1..105 do
          %{"speaker" => "Alice", "text" => "line #{i}", "timestamp" => now_s - 200 + i}
        end

      meeting_id =
        seed_native_dispatched_meeting(
          now_s: now_s,
          group_id: group_id,
          meet_url: meet_url,
          captions: captions
        )

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :none})

      ExUnit.CaptureLog.capture_log(fn ->
        assert :watchdog_terminalized = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)
      end)

      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "done"
      assert is_integer(doc["state"]["left_at"])
      refute Map.has_key?(doc["state"], "native_node")
      assert :not_found = Store.find_active_google_meet(group_id, meet_url)

      # Late callback cannot overwrite terminal status.
      late = %{
        "type" => "meeting_runtime_update",
        "meeting_id" => meeting_id,
        "status" => "failed",
        "error" => "late error"
      }

      assert {:ok, prepared} = RuntimeEvents.prepare(%{}, late)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = RuntimeEvents.apply(prepared, "native-late-failed")
      end)

      assert {:ok, after_late, _} = Store.get(meeting_id)
      assert after_late["state"]["status"] == "done"
      assert after_late["state"]["late_runtime_status"]["status"] == "failed"
    end

    test "unreachable native_runtime with captions waits out grace period then converges to done" do
      now_s = SystemsClock.system_time(:second)

      meeting_id =
        seed_native_dispatched_meeting(
          now_s: now_s,
          captions: [%{"speaker" => "Alice", "text" => "recorded", "timestamp" => now_s - 100}]
        )

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :unavailable})

      # First sweep records runtime_unavailable_since and skips.
      assert :skipped =
               Delivery.deliver_one(meeting_id,
                 watchdog_now_s: now_s,
                 native_unavailable_grace_s: 60
               )

      assert {:ok, doc1, _} = Store.get(meeting_id)
      assert doc1["state"]["status"] == "active"
      assert doc1["state"]["runtime_unavailable_since"] == now_s

      # Within grace period: still skipped.
      assert :skipped =
               Delivery.deliver_one(meeting_id,
                 watchdog_now_s: now_s + 30,
                 native_unavailable_grace_s: 60
               )

      # Past grace period: converges to done.
      ExUnit.CaptureLog.capture_log(fn ->
        assert :watchdog_terminalized =
                 Delivery.deliver_one(meeting_id,
                   watchdog_now_s: now_s + 60,
                   native_unavailable_grace_s: 60
                 )
      end)

      assert {:ok, doc2, _} = Store.get(meeting_id)
      assert doc2["state"]["status"] == "done"
      refute Map.has_key?(doc2["state"], "runtime_unavailable_since")
      refute Map.has_key?(doc2["state"], "native_node")
    end

    test "lost native_runtime without recorded content converges to failed runtime_lost" do
      now_s = SystemsClock.system_time(:second)
      meeting_id = seed_native_dispatched_meeting(now_s: now_s, captions: [])

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :none})

      ExUnit.CaptureLog.capture_log(fn ->
        assert :watchdog_terminalized = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)
      end)

      assert {:ok, doc, _} = Store.get(meeting_id)
      assert doc["state"]["status"] == "failed"
      assert doc["state"]["left_at"] == now_s
      assert doc["state"]["watchdog"]["reason"] == "runtime_lost"
      refute Map.has_key?(doc["state"], "native_node")
    end

    test "healthy live native_runtime meeting within 30s does not write watchdog_probe or change ETag" do
      now_s = SystemsClock.system_time(:second)
      meeting_id = seed_native_dispatched_meeting(now_s: now_s, captions: [])

      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(meeting_id, fn state ->
                 Map.put(state, "last_seen_live_at", now_s - 10)
               end)

      assert {:ok, before_doc, before_etag} = Store.get(meeting_id)
      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :live})

      assert :skipped = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)

      assert {:ok, after_doc, after_etag} = Store.get(meeting_id)
      assert after_etag == before_etag
      assert after_doc == before_doc
      refute Map.has_key?(after_doc["state"], "watchdog_probe")
    end

    test "find_active_google_meet immediately converges and unblocks when native_runtime reports :none" do
      now_s = SystemsClock.system_time(:second)
      group_id = "grp-rejoin-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      meet_url = "https://meet.google.com/bcd-efgh-ijk"

      meeting_id =
        seed_native_dispatched_meeting(
          now_s: now_s,
          group_id: group_id,
          meet_url: meet_url,
          captions: [%{"speaker" => "Bob", "text" => "still captured", "timestamp" => now_s - 50}]
        )

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :live})
      assert {:ok, ^meeting_id, _state} = Store.find_active_google_meet(group_id, meet_url)

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :none})
      assert :not_found = Store.find_active_google_meet(group_id, meet_url)

      assert {:ok, doc, _} = Store.get(meeting_id)
      assert doc["state"]["status"] == "done"
      refute Map.has_key?(doc["state"], "native_node")
    end

    test "find_active_google_meet fails closed when watchdog_probe is held" do
      now_s = SystemsClock.system_time(:second)
      group_id = "grp-held-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      meet_url = "https://meet.google.com/cde-fghi-jkl"

      meeting_id =
        seed_native_dispatched_meeting(
          now_s: now_s,
          group_id: group_id,
          meet_url: meet_url
        )

      assert {:ok, _gen, _doc} =
               Store.claim_native_liveness_probe(meeting_id, "other-node@10.0.0.9")

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :none})
      assert {:ok, ^meeting_id, _state} = Store.find_active_google_meet(group_id, meet_url)

      assert {:ok, doc, _} = Store.get(meeting_id)
      assert doc["state"]["status"] == "active"
    end

    test "old watchdog probe cannot kill a newly claimed join_dispatch round" do
      now_s = SystemsClock.system_time(:second)
      meeting_id = seed_native_dispatched_meeting(now_s: now_s, captions: [])

      assert {:ok, old_gen, _doc} =
               Store.claim_native_liveness_probe(meeting_id, "old-watchdog@10.0.0.1")

      # Mark current join_dispatch as failed so a new retry round can claim it.
      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(meeting_id, fn state ->
                 put_in(state, ["join_dispatch", "status"], "failed")
               end)

      assert {:ok, :claimed, claimed_doc, _etag, _dispatch} =
               Store.claim_join_dispatch(
                 meeting_id,
                 %{"generation" => "gen-retry-2", "claimed_by" => "node-2"},
                 liveness: :none
               )

      refute Map.has_key?(claimed_doc["state"], "watchdog_probe")
      refute Map.has_key?(claimed_doc["state"], "runtime_unavailable_since")

      assert {:error, :fenced} =
               Store.converge_native_runtime_lost(meeting_id,
                 generation: old_gen,
                 now_s: now_s,
                 expected_native_node: "pod-1@10.0.0.1"
               )

      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "active"
      assert get_in(doc, ["state", "join_dispatch", "generation"]) == "gen-retry-2"
    end

    test "converge_native_runtime_lost rejects stale unavailable grace after concurrent :live refresh" do
      now_s = SystemsClock.system_time(:second)
      meeting_id = seed_native_dispatched_meeting(now_s: now_s, captions: [])

      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(meeting_id, fn state ->
                 Map.put(state, "runtime_unavailable_since", now_s - 120)
               end)

      # Worker B refreshes :live and clears runtime_unavailable_since.
      assert {:ok, gen_b, _doc} = Store.claim_native_liveness_probe(meeting_id, "node-b")
      assert {:ok, refreshed_doc, _etag} = Store.refresh_native_liveness(meeting_id, now_s, gen_b)
      refute Map.has_key?(refreshed_doc["state"], "runtime_unavailable_since")

      # Worker A claims a probe and tries to converge under require_unavailable_grace_s: 60.
      assert {:ok, gen_a, _doc} = Store.claim_native_liveness_probe(meeting_id, "node-a")

      assert {:error, :grace_not_elapsed} =
               Store.converge_native_runtime_lost(meeting_id,
                 generation: gen_a,
                 now_s: now_s,
                 expected_native_node: refreshed_doc["state"]["native_node"],
                 require_unavailable_grace_s: 60
               )

      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "active"
    end

    test "find_active_google_meet fails closed when native_node changes before fenced convergence" do
      now_s = SystemsClock.system_time(:second)
      group_id = "grp-race-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      meet_url = "https://meet.google.com/def-ghij-klm"

      meeting_id =
        seed_native_dispatched_meeting(
          now_s: now_s,
          group_id: group_id,
          meet_url: meet_url
        )

      defmodule NodeChangeOnSecondProbeDispatch do
        @behaviour SalixMeet.Ports.MeetingDispatch
        @impl true
        def join(_), do: {:error, :unused}
        @impl true
        def send_chat(_), do: {:error, :unused}
        @impl true
        def session_status(%{"meeting_id" => id}) do
          count = SystemsRuntime.get_env(:salix_meet, :probe_race_count, 0) + 1
          SystemsRuntime.put_env(:salix_meet, :probe_race_count, count)

          if count == 2 do
            {:ok, _doc, _etag} =
              Store.update_state_retrying(id, &Map.put(&1, "native_node", "new-pod@10.0.0.2"))
          end

          {:ok, :none}
        end
      end

      prev = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, NodeChangeOnSecondProbeDispatch)
      SystemsRuntime.put_env(:salix_meet, :probe_race_count, 0)

      on_exit(fn ->
        if is_nil(prev),
          do: SystemsRuntime.delete_env(:salix_meet, :meeting_dispatch_mod),
          else: SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, prev)

        SystemsRuntime.delete_env(:salix_meet, :probe_race_count)
      end)

      assert {:ok, ^meeting_id, state} = Store.find_active_google_meet(group_id, meet_url)
      assert state["native_node"] == "new-pod@10.0.0.2"

      assert {:ok, doc, _} = Store.get(meeting_id)
      assert doc["state"]["status"] == "active"
    end

    test "claim_join_dispatch :live recovery clears stale watchdog_probe and runtime_unavailable_since" do
      now_s = SystemsClock.system_time(:second)
      meeting_id = seed_native_dispatched_meeting(now_s: now_s, captions: [])

      # Put the meeting into a failed join_dispatch with stale unavailable_since (>60s) and probe.
      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(meeting_id, fn state ->
                 state
                 |> Map.put("runtime_unavailable_since", now_s - 61)
                 |> Map.put("watchdog_probe", %{"generation" => "old-probe", "owner" => "old"})
                 |> Map.put("join_dispatch", %{
                   "status" => "failed",
                   "generation" => "gen-1",
                   "attempt_count" => 1,
                   "last_error" => "transient"
                 })
               end)

      claim = %{"generation" => "gen-2", "claimed_by" => "node-recover"}

      assert {:ok, :dispatched, recovered_doc, _etag, _dispatch} =
               Store.claim_join_dispatch(meeting_id, claim, liveness: :live)

      refute Map.has_key?(recovered_doc["state"], "watchdog_probe")
      refute Map.has_key?(recovered_doc["state"], "runtime_unavailable_since")
      assert is_integer(recovered_doc["state"]["last_seen_live_at"])

      # A subsequent single :unavailable probe must not immediately kill the recovered meeting.
      assert {:ok, gen, _doc} = Store.claim_native_liveness_probe(meeting_id, "node-a")

      assert {:error, :grace_not_elapsed} =
               Store.converge_native_runtime_lost(meeting_id,
                 generation: gen,
                 now_s: now_s,
                 expected_native_node: recovered_doc["state"]["native_node"],
                 expected_dispatch_generation: "gen-2",
                 require_unavailable_grace_s: 60
               )

      assert {:ok, doc, _etag} = Store.get(meeting_id)
      assert doc["state"]["status"] == "active"
    end

    test "lost native_runtime for comma personal_bot without transcript publishes terminal status and syncs live status failed" do
      now_s = SystemsClock.system_time(:second)

      overrides = [
        {:salix_meet, :comma_chat_mod, WatchdogCommaChat},
        {:salix_meet, :agent_runtime_mod, SalixMeet.TestAgentRuntime},
        {:salix_meet, :provider_mod, SalixMeet.ProviderDispatcher},
        {:salix_meet, :meeting_status_notifier_mod, SalixMeet.ProviderDispatcher}
      ]

      previous =
        Enum.map(overrides, fn {app, key, value} ->
          old = SystemsRuntime.fetch_env(app, key)
          SystemsRuntime.put_env(app, key, value)
          {app, key, old}
        end)

      on_exit(fn ->
        Enum.each(previous, fn
          {app, key, {:ok, value}} -> SystemsRuntime.put_env(app, key, value)
          {app, key, :error} -> SystemsRuntime.delete_env(app, key)
        end)
      end)

      tenant_id = SalixStore.Ids.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant_id)

      assert {:ok, _} =
               S3.put(
                 Keys.ctl_group(group_id),
                 Jason.encode!(%{
                   "tenant_id" => tenant_id,
                   "group_id" => group_id,
                   "name" => "Workspace",
                   "created_at" => now_s,
                   "updated_at" => now_s
                 }),
                 if_none_match: "*"
               )

      assert {:ok, _meeting_agent} = SalixMeet.Runtime.start_for_group(tenant_id, group_id)

      meeting_id =
        seed_native_dispatched_meeting(
          now_s: now_s,
          group_id: group_id,
          captions: [],
          extra_state: %{
            "tenant_id" => tenant_id,
            "provider" => "comma",
            "meeting_agent_id" => "agt-meet-comma",
            "comma_ref" => %{
              "personal_bot" => true,
              "task_conversation_id" => "conv-task-1"
            }
          }
        )

      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :none})

      ExUnit.CaptureLog.capture_log(fn ->
        assert :watchdog_terminalized = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)
      end)

      assert {:ok, after_loss, _etag} = Store.get(meeting_id)
      assert after_loss["state"]["status"] == "failed"
      refute get_in(after_loss, ["state", "delivery", "status"]) == "failed_terminal"

      assert :published = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)

      assert {:ok, after_publish, _etag} = Store.get(meeting_id)
      assert after_publish["state"]["delivery"]["status"] == "published"

      settle_receive({:comma_live_status, ^group_id, ^meeting_id, "failed"})
    end

    test "calendar autojoin meeting losing native_runtime before joining becomes retryable instead of terminal failed" do
      now_s = SystemsClock.system_time(:second)
      meeting_id = "mtg-cal-retry-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      state = %{
        "tenant_id" => "ten-native",
        "group_id" => "grp-native",
        "provider" => "slack",
        "connect_id" => "conn-native",
        "meet_url" => "https://meet.google.com/cal-retr-y01",
        "runtime_source" => "native_runtime",
        "native_node" => "old-pod@10.0.0.1",
        "status" => "joining",
        "join_requested_at" => (now_s - 60) * 1_000,
        "joined_at" => nil,
        "end_at" => now_s + 1_800,
        "source" => %{"kind" => "calendar", "event_id" => "evt-cal-1"},
        "join_dispatch" => %{
          "status" => "dispatched",
          "generation" => "gen-cal-1",
          "claimed_by" => "node-1",
          "claimed_at" => (now_s - 60) * 1_000,
          "attempt_count" => 1
        },
        "slack_ref" => %{"channel_id" => "C1", "thread_ts" => "222.333"},
        "captions" => []
      }

      assert {:ok, _doc, _etag} = Store.create_once(meeting_id, state: state)
      SystemsRuntime.put_env(:salix_meet, :watchdog_test_answer, {:ok, :none})

      ExUnit.CaptureLog.capture_log(fn ->
        assert :skipped = Delivery.deliver_one(meeting_id, watchdog_now_s: now_s)
      end)

      settle_receive(
        {:probe,
         %{
           "meeting_id" => ^meeting_id,
           "native_node" => "old-pod@10.0.0.1",
           "timeout_ms" => 1_500
         }}
      )

      assert {:ok, updated_doc, _etag} = Store.get(meeting_id)
      assert updated_doc["state"]["status"] == "joining"
      assert updated_doc["state"]["join_dispatch"]["status"] == "failed"
      assert updated_doc["state"]["join_dispatch"]["generation"] == "gen-cal-1"
      assert updated_doc["state"]["join_dispatch"]["claimed_by"] == "node-1"
      assert updated_doc["state"]["join_dispatch"]["attempt_count"] == 1
      assert updated_doc["state"]["join_dispatch"]["last_error"] == ":runtime_lost"
      refute Map.has_key?(updated_doc["state"], "native_node")
      refute Map.has_key?(updated_doc["state"], "watchdog_probe")
      refute Map.has_key?(updated_doc["state"], "runtime_unavailable_since")
      assert Store.join_retry_candidate?(updated_doc)
    end
  end
end
