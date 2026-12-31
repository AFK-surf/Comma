defmodule SalixMeet.MeetingTest do
  require SystemsRuntime.Proc

  @moduledoc """
  Meeting leadership and state share `meet/{id}/state.json`: the lease is folded
  into that object via CAS, so a single ETag fences both leadership
  renewal and state mutation. Two contending nodes → exactly one wins;
  `join_requested_at` is stamped at most once; state is resumable across
  reloads; a stale leader is fenced on renew. Against the Fake backend.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixMeet"]
  alias SalixMeet.{Delivery, FallbackMessageManifest, Meeting, Store}
  alias SalixStore.Crypto

  defmodule CountingS3Counter do
    use Agent

    def start_link(_opts), do: Agent.start_link(fn -> 0 end, name: __MODULE__)
    def increment, do: Agent.update(__MODULE__, &(&1 + 1))
    def value, do: Agent.get(__MODULE__, & &1)
  end

  defmodule CountingS3 do
    @behaviour SalixStore.S3

    alias SalixStore.S3.Fake

    defdelegate put(key, body, opts), to: Fake
    defdelegate put_stream(key, stream, opts), to: Fake
    defdelegate multipart_create(key, opts), to: Fake
    defdelegate multipart_upload_part(key, upload_id, part_number, body), to: Fake
    defdelegate multipart_complete(key, upload_id, parts), to: Fake
    defdelegate multipart_abort(key, upload_id), to: Fake

    def get(key, opts) do
      CountingS3Counter.increment()
      Fake.get(key, opts)
    end

    defdelegate stream(key, opts), to: Fake
    defdelegate head(key), to: Fake
    defdelegate delete(key, opts), to: Fake
    defdelegate list(prefix, opts), to: Fake
  end

  defmodule HeartbeatCrashProbe do
    use Agent

    def start_link(_opts),
      do: Agent.start_link(fn -> %{armed: false, test_pid: nil} end, name: __MODULE__)

    def arm(test_pid),
      do: Agent.update(__MODULE__, &%{&1 | armed: true, test_pid: test_pid})

    def raise_if_armed do
      case Agent.get_and_update(__MODULE__, fn state ->
             if state.armed do
               {{:raise, state.test_pid}, %{state | armed: false}}
             else
               {:ok, state}
             end
           end) do
        {:raise, test_pid} ->
          SystemsRuntime.Proc.send(test_pid, :heartbeat_backend_raised)
          raise "simulated heartbeat backend crash"

        :ok ->
          :ok
      end
    end
  end

  defmodule HeartbeatCrashS3 do
    @behaviour SalixStore.S3

    alias SalixStore.S3.Fake

    defdelegate put(key, body, opts), to: Fake
    defdelegate put_stream(key, stream, opts), to: Fake
    defdelegate multipart_create(key, opts), to: Fake
    defdelegate multipart_upload_part(key, upload_id, part_number, body), to: Fake
    defdelegate multipart_complete(key, upload_id, parts), to: Fake
    defdelegate multipart_abort(key, upload_id), to: Fake

    def get(key, opts) do
      SalixMeet.MeetingTest.HeartbeatCrashProbe.raise_if_armed()
      Fake.get(key, opts)
    end

    defdelegate stream(key, opts), to: Fake
    defdelegate head(key), to: Fake
    defdelegate delete(key, opts), to: Fake
    defdelegate list(prefix, opts), to: Fake
  end

  defmodule TerminalCheckpointFaultS3 do
    @behaviour SalixStore.S3

    alias SalixStore.S3.Fake

    def arm, do: SystemsRuntime.put_env(:salix_meet, :r8_s3_fault, :fail_next_put)
    def disarm, do: SystemsRuntime.delete_env(:salix_meet, :r8_s3_fault)

    def put(key, body, opts) do
      if SystemsRuntime.get_env(:salix_meet, :r8_s3_fault) == :fail_next_put and
           String.ends_with?(key, "/state.json") do
        SystemsRuntime.put_env(:salix_meet, :r8_s3_fault, :fail_next_get)
        {:error, :precondition_failed}
      else
        Fake.put(key, body, opts)
      end
    end

    def get(key, opts) do
      if SystemsRuntime.get_env(:salix_meet, :r8_s3_fault) == :fail_next_get and
           String.ends_with?(key, "/state.json") do
        SystemsRuntime.delete_env(:salix_meet, :r8_s3_fault)
        {:error, :s3_read_failed}
      else
        Fake.get(key, opts)
      end
    end

    defdelegate put_stream(key, stream, opts), to: Fake
    defdelegate multipart_create(key, opts), to: Fake
    defdelegate multipart_upload_part(key, upload_id, part_number, body), to: Fake
    defdelegate multipart_complete(key, upload_id, parts), to: Fake
    defdelegate multipart_abort(key, upload_id), to: Fake
    defdelegate stream(key, opts), to: Fake
    defdelegate head(key), to: Fake
    defdelegate delete(key, opts), to: Fake
    defdelegate list(prefix, opts), to: Fake
  end

  setup do
    # These fixtures exercise the retained synchronous adapter / downstream
    # publication contract. Router-owned generation has dedicated integration tests.
    previous_router_summary = SystemsRuntime.get_env(:salix_meet, :router_summary_mod)
    SystemsRuntime.delete_env(:salix_meet, :router_summary_mod)

    on_exit(fn ->
      if previous_router_summary,
        do: SystemsRuntime.put_env(:salix_meet, :router_summary_mod, previous_router_summary),
        else: SystemsRuntime.delete_env(:salix_meet, :router_summary_mod)
    end)

    prev = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_driver = SystemsRuntime.get_env(:salix_meet, :runtime_driver)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_meet, :runtime_driver, __MODULE__.RuntimeDriver)
    start_supervised!(SalixStore.S3.Fake)
    SalixStore.S3.Fake.reset()
    start_supervised!(__MODULE__.RuntimeDriver)

    on_exit(fn ->
      stop_all_meetings()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev)
      restore_env(:salix_meet, :runtime_driver, prev_driver)
      SystemsRuntime.delete_env(:salix_meet, :meeting_test_join_result)
    end)

    {:ok, id: "meet-#{SystemsRuntime.Proc.unique_integer([:positive])}"}
  end

  defmodule RuntimeDriver do
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def join(doc) do
      Agent.update(__MODULE__, &[doc | &1])

      case SystemsRuntime.get_env(:salix_meet, :meeting_test_join_result, :ok) do
        fun when is_function(fun, 1) -> fun.(doc)
        other -> other
      end
    end

    def calls, do: Agent.get(__MODULE__, &Enum.reverse/1)
  end

  defmodule StatusNotifier do
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def notify(meeting_id, state, event) do
      Agent.update(__MODULE__, &[{meeting_id, state, event} | &1])

      case SystemsRuntime.get_env(:salix_meet, :meeting_test_notify_result, :ok) do
        fun when is_function(fun, 3) -> fun.(meeting_id, state, event)
        other -> other
      end
    end

    def events, do: Agent.get(__MODULE__, &Enum.reverse/1)
  end

  defmodule CompensatingDispatch do
    use Agent
    @behaviour SalixMeet.Ports.MeetingDispatch

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    @impl true
    def join(_payload), do: :ok

    @impl true
    def leave(payload) do
      Agent.update(__MODULE__, &[payload | &1])

      case SystemsRuntime.get_env(:salix_meet, :meeting_test_leave_result, :ok) do
        fun when is_function(fun, 1) -> fun.(payload)
        other -> other
      end
    end

    @impl true
    def send_chat(_payload), do: :ok

    @impl true
    def session_status(payload) do
      case SystemsRuntime.get_env(:salix_meet, :meeting_test_session_status_result, {:ok, :none}) do
        fun when is_function(fun, 1) -> fun.(payload)
        other -> other
      end
    end

    def leave_calls, do: Agent.get(__MODULE__, &Enum.reverse/1)
  end

  describe "create_once" do
    test "creates exactly once; second is :exists", %{id: id} do
      assert {:ok, doc, _etag} = Store.create_once(id)
      assert doc["id"] == id
      assert doc["epoch"] == 0
      assert doc["leader_node"] == nil
      assert doc["join_requested_at"] == nil
      assert {:error, :exists} = Store.create_once(id)
    end
  end

  describe "leadership via CAS on the state object" do
    test "two nodes contend → exactly one wins", %{id: id} do
      t0 = 1_000_000
      assert {:ok, _doc, etag} = Store.create_once(id, now: t0)

      # Both nodes read the same fresh (unowned) doc + ETag, then race the CAS.
      assert {:ok, doc_a, etag_a} =
               Store.claim_leader(id, "node-a", etag, now: t0, ttl_ms: 30_000)

      assert doc_a["leader_node"] == "node-a"
      assert doc_a["epoch"] == 1

      # node-b raced with the SAME (now stale) ETag → loses the CAS.
      assert {:error, :lost} = Store.claim_leader(id, "node-b", etag, now: t0, ttl_ms: 30_000)

      # Re-reading, node-b sees a live, unexpired leader → held_by.
      assert {:ok, _doc, live_etag} = Store.get(id)

      assert {:error, {:held_by, "node-a", _until}} =
               Store.claim_leader(id, "node-b", live_etag, now: t0 + 5_000, ttl_ms: 30_000)

      # node-a renews under its held ETag.
      assert {:ok, doc_a2, _etag} =
               Store.claim_leader(id, "node-a", etag_a, now: t0 + 1_000, ttl_ms: 30_000)

      assert doc_a2["epoch"] == 2
    end

    test "stale leader is stealable; the stale ETag renew is fenced", %{id: id} do
      t0 = 1_000_000
      {:ok, _doc, etag} = Store.create_once(id, now: t0)
      {:ok, _doc_a, etag_a} = Store.claim_leader(id, "node-a", etag, now: t0, ttl_ms: 30_000)

      # After the lease expires, node-b steals via a fresh read.
      {:ok, _doc, etag1} = Store.get(id)

      assert {:ok, doc_b, _etag_b} =
               Store.claim_leader(id, "node-b", etag1, now: t0 + 40_000, ttl_ms: 30_000)

      assert doc_b["leader_node"] == "node-b"
      assert doc_b["epoch"] == 2

      # node-a's stale ETag can no longer renew — fenced.
      assert {:error, :lost} =
               Store.claim_leader(id, "node-a", etag_a, now: t0 + 41_000, ttl_ms: 30_000)
    end
  end

  describe "join-at-most-once" do
  end

  describe "resumable state" do
    test "update_state under a stale ETag is fenced", %{id: id} do
      {:ok, _doc, etag} = Store.create_once(id)
      {:ok, _doc, etag1} = Store.claim_leader(id, "node-a", etag, ttl_ms: 30_000)
      {:ok, _doc, _etag2} = Store.update_state(id, etag1, fn s -> Map.put(s, "x", 1) end)

      # etag1 is now stale → fenced.
      assert {:error, :lost} = Store.update_state(id, etag1, fn s -> Map.put(s, "x", 2) end)
    end
  end

  describe "delivery claims" do
    test "failure updates require the exact node and attempt generation", %{id: id} do
      assert {:ok, _doc, _etag} =
               Store.create_once(id, state: %{"status" => "done"})

      assert {:ok, _doc, _etag, claim_1} =
               Store.claim_delivery(id, "node-a", now: 1_000)

      assert {:ok, failed_doc, _etag} =
               Store.fail_delivery_retrying(id, claim_1, "first failure", now: 1_100)

      assert failed_doc["state"]["delivery"]["status"] == "failed"
      assert failed_doc["state"]["delivery"]["error"] == "first failure"

      assert {:ok, _doc, _etag, claim_2} =
               Store.claim_delivery(id, "node-a", now: 2_000)

      assert claim_2 == %{"claim_node" => "node-a", "attempt_count" => 2}
      assert {:ok, before_stale, before_etag} = Store.get(id)

      assert {:error, :fenced} =
               Store.fail_delivery_retrying(id, claim_1, "stale failure", now: 2_100)

      assert {:ok, after_stale, after_etag} = Store.get(id)
      assert {after_stale, after_etag} == {before_stale, before_etag}
      assert after_stale["state"]["delivery"]["status"] == "delivering"
      assert after_stale["state"]["delivery"]["error"] == ""
    end

    test "a claim heartbeat postpones reclaim without changing its generation", %{id: id} do
      assert {:ok, _doc, _etag} =
               Store.create_once(id, state: %{"status" => "done"})

      assert {:ok, _doc, _etag, claim} =
               Store.claim_delivery(id, "node-a", now: 1_000)

      assert {:ok, heartbeat_doc, _etag} =
               Store.heartbeat_delivery(id, claim, now: 1_090)

      assert heartbeat_doc["state"]["delivery"]["last_attempt_at"] == 1_090

      assert {:error, :not_claimable} =
               Store.claim_delivery(id, "node-b", now: 1_120, reclaim_after_ms: 100)

      assert {:ok, _doc, _etag, replacement} =
               Store.claim_delivery(id, "node-b", now: 1_190, reclaim_after_ms: 100)

      assert replacement == %{"claim_node" => "node-b", "attempt_count" => 2}
    end
  end

  defmodule FlipAttribution do
    @behaviour SalixMeet.Ports.OwnerAttribution

    @impl true
    def attribute(_state, summary) do
      id = SystemsRuntime.get_env(:salix_meet, :test_flip_owner_id, "U1")

      items =
        summary["action_items"]
        |> List.wrap()
        |> Enum.map(&Map.put(&1, "owner_slack_id", id))

      {:ok, Map.put(summary, "action_items", items)}
    end
  end

  defmodule BlockingHeartbeatSummary do
    @behaviour SalixMeet.Ports.Summary

    @impl true
    def summarize(_state), do: :skip

    @impl true
    def summarize(_state, _context) do
      test_pid = SystemsRuntime.fetch_env!(:salix_meet, :heartbeat_test_pid)
      SystemsRuntime.Proc.send(test_pid, {:heartbeat_summary_started, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :finish -> :skip
      end
    end
  end

  defmodule ContextSummary do
    @behaviour SalixMeet.Ports.Summary

    @impl true
    def summarize(_state), do: :skip

    @impl true
    def prepare_context(_state) do
      context = %{
        "version" => 2,
        "source" => "calibrated+chat",
        "transcript" => "[00:00] Alice: ship it\n\nIn-meeting chat:\nBob: Alice owns it",
        "captions_transcript" => "[00:00] Alice: ship the release",
        "asr_transcript" => "[00:00:01] Unknown: ship it",
        "calibration" => %{
          "mode" => "chunked",
          "complete" => true,
          "planned_chunks" => 2,
          "calibrated_chunks" => 2,
          "fallback_chunks" => 0,
          "transcript" => "must not be duplicated into the durable audit metadata"
        },
        "duration_seconds" => 301
      }

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :context_test_pid),
        {:prepared_context, context}
      )

      {:ok, context}
    end

    @impl true
    def summarize(_state, context) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :context_test_pid),
        {:summary_context, context}
      )

      {:ok,
       %{
         "title" => "Context test",
         "action_items" => [%{"description" => "Ship", "owner" => "Alice"}]
       }}
    end
  end

  defmodule DerivationSummary do
    @behaviour SalixMeet.Ports.Summary

    @impl true
    def summarize(_state), do: :skip

    @impl true
    def prepare_context(state) do
      context = SystemsRuntime.fetch_env!(:salix_meet, :summary_derivation_test_context)

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :summary_derivation_test_pid),
        {:summary_derivation_context_prepared, state["summary"], context}
      )

      {:ok, context}
    end

    @impl true
    def summarize(state, context) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :summary_derivation_test_pid),
        {:summary_derivation_called, state["summary"], context}
      )

      case SystemsRuntime.get_env(:salix_meet, :summary_derivation_runtime_update) do
        update when is_map(update) ->
          {:ok, _doc, _etag} =
            SalixMeet.Store.update_state_retrying(state["meeting_id"], &Map.merge(&1, update))

        _ ->
          :ok
      end

      SystemsRuntime.fetch_env!(:salix_meet, :summary_derivation_test_result)
    end
  end

  defmodule ControlledAttribution do
    @behaviour SalixMeet.Ports.OwnerAttribution

    @impl true
    def attribute(_state, summary), do: {:ok, summary}

    @impl true
    def attribute(state, summary, context) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :summary_derivation_test_pid),
        {:summary_derivation_attribution, summary, context}
      )

      case SystemsRuntime.get_env(:salix_meet, :summary_derivation_attribution_runtime_update) do
        update when is_map(update) ->
          {:ok, _doc, _etag} =
            SalixMeet.Store.update_state_retrying(state["meeting_id"], &Map.merge(&1, update))

        _ ->
          :ok
      end

      case SystemsRuntime.get_env(:salix_meet, :summary_derivation_attribution_result, :pass) do
        :pass -> {:ok, summary}
        result -> result
      end
    end
  end

  defmodule ContextAttribution do
    @behaviour SalixMeet.Ports.OwnerAttribution

    @impl true
    def attribute(_state, summary), do: {:ok, summary}

    @impl true
    def attribute(_state, summary, context) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :context_test_pid),
        {:attribution_context, context}
      )

      enriched =
        update_in(summary, ["action_items", Access.at(0)], fn item ->
          Map.put(item, "owner_slack_id", "U1")
        end)

      {:ok, enriched}
    end
  end

  defmodule RacingContextSummary do
    @behaviour SalixMeet.Ports.Summary

    @impl true
    def summarize(_state), do: :skip

    @impl true
    def prepare_context(state) do
      changed = %{
        "title" => "Changed after context preparation",
        "action_items" => [%{"description" => "Different task", "owner" => "Bob"}]
      }

      {:ok, _doc, _etag} =
        SalixMeet.Store.update_state_retrying(state["meeting_id"], fn live ->
          Map.put(live, "summary", changed)
        end)

      {:ok,
       %{
         "source" => "captions",
         "transcript" => "[00:00] Alice: the original task belongs to Alice"
       }}
    end
  end

  defmodule RacingAttribution do
    @behaviour SalixMeet.Ports.OwnerAttribution

    @impl true
    def attribute(_state, summary), do: {:ok, summary}

    @impl true
    def attribute(state, summary, _context) do
      late_summary = %{
        "title" => "Late runtime S1",
        "action_items" => [%{"description" => "Different task", "owner" => "Bob"}]
      }

      {:ok, _doc, _etag} =
        SalixMeet.Store.update_state_retrying(state["meeting_id"], fn live ->
          Map.put(live, "summary", late_summary)
        end)

      enriched =
        update_in(summary, ["action_items", Access.at(0)], fn item ->
          Map.put(item, "owner_slack_id", "U1")
        end)

      {:ok, enriched}
    end
  end

  describe "canonical owner-attribution context" do
    test "the summary and attribution consume the same checkpointed transcript", %{id: id} do
      previous_summary = SystemsRuntime.get_env(:salix_meet, :summary_mod)
      previous_attribution = SystemsRuntime.get_env(:salix_meet, :owner_attribution_mod)
      previous_pid = SystemsRuntime.get_env(:salix_meet, :context_test_pid)

      SystemsRuntime.put_env(:salix_meet, :summary_mod, ContextSummary)
      SystemsRuntime.put_env(:salix_meet, :owner_attribution_mod, ContextAttribution)
      SystemsRuntime.put_env(:salix_meet, :context_test_pid, SystemsRuntime.Proc.self())

      on_exit(fn ->
        restore_env(:salix_meet, :summary_mod, previous_summary)
        restore_env(:salix_meet, :owner_attribution_mod, previous_attribution)
        restore_env(:salix_meet, :context_test_pid, previous_pid)
      end)

      state = %{"status" => "done", "provider" => "slack", "summary" => %{}}
      assert {:ok, _doc, _etag} = Store.create_once(id, state: state)
      assert {:ok, _doc, _etag, claim} = Store.claim_delivery(id, "node-a", now: 1_000)

      assert {:ok, summary} = Delivery.prepare_summary_for_delivery(id, state, claim)
      assert summary["title"] == "Context test"

      settle_receive({:prepared_context, prepared})
      settle_receive({:summary_context, summary_context})
      settle_receive({:attribution_context, attribution_context})
      assert summary_context["transcript"] == attribution_context["transcript"]
      assert summary_context["source"] == attribution_context["source"]

      assert summary_context["transcript_fingerprint"] ==
               attribution_context["transcript_fingerprint"]

      assert summary_context["captions_transcript"] == prepared["captions_transcript"]
      assert summary_context["asr_transcript"] == prepared["asr_transcript"]
      assert summary_context["captions_fingerprint"] =~ ~r/\Asha256:[0-9a-f]{64}\z/
      assert summary_context["asr_fingerprint"] =~ ~r/\Asha256:[0-9a-f]{64}\z/
      assert summary_context["duration_seconds"] == 301

      assert summary_context["calibration"] == %{
               "mode" => "chunked",
               "complete" => true,
               "planned_chunks" => 2,
               "calibrated_chunks" => 2,
               "fallback_chunks" => 0
             }

      refute Map.has_key?(summary_context["calibration"], "transcript")

      assert attribution_context["transcript"] == prepared["transcript"]
      assert attribution_context["source"] == prepared["source"]

      assert {:ok, persisted, _etag} = Store.get(id)

      checkpoint = get_in(persisted, ["state", "delivery", "owner_attribution_context"])
      assert checkpoint == attribution_context

      assert get_in(persisted, [
               "state",
               "delivery",
               "owner_attribution_v2",
               "items",
               "0",
               "user_id"
             ]) == "U1"
    end
  end

  describe "summary derivation checkpoint" do
    setup do
      keys = [
        :summary_mod,
        :owner_attribution_mod,
        :summary_derivation_test_pid,
        :summary_derivation_test_context,
        :summary_derivation_test_result,
        :summary_derivation_attribution_result,
        :summary_derivation_runtime_update,
        :summary_derivation_attribution_runtime_update
      ]

      previous = Map.new(keys, &{&1, SystemsRuntime.get_env(:salix_meet, &1)})

      SystemsRuntime.put_env(:salix_meet, :summary_mod, DerivationSummary)
      SystemsRuntime.put_env(:salix_meet, :owner_attribution_mod, ControlledAttribution)

      SystemsRuntime.put_env(
        :salix_meet,
        :summary_derivation_test_pid,
        SystemsRuntime.Proc.self()
      )

      SystemsRuntime.put_env(:salix_meet, :summary_derivation_test_context, derivation_context())
      SystemsRuntime.put_env(:salix_meet, :summary_derivation_test_result, :skip)
      SystemsRuntime.put_env(:salix_meet, :summary_derivation_attribution_result, :pass)

      on_exit(fn ->
        Enum.each(previous, fn {key, value} -> restore_env(:salix_meet, key, value) end)
      end)

      :ok
    end

    test "an existing runtime summary is regenerated from v2 captions and ASR", %{id: id} do
      runtime_summary = %{
        "title" => "Runtime summary",
        "action_items" => [%{"description" => "Old task", "owner" => "Unknown"}]
      }

      generated_summary = %{
        "title" => "Evidence-derived summary",
        "action_items" => [%{"description" => "Ship", "owner" => "Alice"}]
      }

      SystemsRuntime.put_env(
        :salix_meet,
        :summary_derivation_test_result,
        {:ok, generated_summary}
      )

      state = %{"status" => "done", "provider" => "slack", "summary" => runtime_summary}
      assert {:ok, _doc, _etag} = Store.create_once(id, state: state)
      assert {:ok, _doc, _etag, claim} = Store.claim_delivery(id, "node-a", now: 1_000)

      assert {:ok, ^generated_summary} =
               Delivery.prepare_summary_for_delivery(id, state, claim)

      settle_receive({:summary_derivation_context_prepared, ^runtime_summary, prepared_context})
      settle_receive({:summary_derivation_called, ^runtime_summary, summary_context})
      assert summary_context["captions_transcript"] == prepared_context["captions_transcript"]
      assert summary_context["asr_transcript"] == prepared_context["asr_transcript"]

      assert {:ok, persisted, _etag} = Store.get(id)
      persisted_state = persisted["state"]
      persisted_context = get_in(persisted_state, ["delivery", "owner_attribution_context"])
      derivation = get_in(persisted_state, ["delivery", "summary_derivation"])

      assert persisted_state["summary"] == generated_summary
      assert derivation == summary_derivation_marker(generated_summary, persisted_context)

      assert persisted_context["summary_fingerprint"] ==
               SalixMeet.OwnerAttributionSnapshot.fingerprint(generated_summary)
    end
  end

  describe "owner attribution checkpoint" do
    setup %{id: id} do
      prev_mod = SystemsRuntime.get_env(:salix_meet, :owner_attribution_mod)
      SystemsRuntime.put_env(:salix_meet, :owner_attribution_mod, FlipAttribution)
      SystemsRuntime.put_env(:salix_meet, :test_flip_owner_id, "U1")

      on_exit(fn ->
        restore_env(:salix_meet, :owner_attribution_mod, prev_mod)
        SystemsRuntime.delete_env(:salix_meet, :test_flip_owner_id)
      end)

      assert {:ok, _doc, _etag} =
               Store.create_once(id, state: %{"status" => "done", "provider" => "slack"})

      assert {:ok, _doc, _etag, claim} = Store.claim_delivery(id, "node-a", now: 1_000)
      {:ok, claim: claim}
    end

    test "attributes once into delivery state and reuses the immutable checkpoint",
         %{id: id, claim: claim} do
      state = %{"status" => "done", "provider" => "slack"}
      summary = %{"action_items" => [%{"description" => "x", "owner" => "Alice"}]}

      assert {:ok, clean} =
               Delivery.prepare_summary_for_delivery(
                 id,
                 Map.put(state, "summary", summary),
                 claim
               )

      refute Map.has_key?(hd(clean["action_items"]), "owner_slack_id")
      refute Map.has_key?(clean, "owner_attribution_done")

      assert {:ok, first, _etag} = Store.get(id)

      assert get_in(first, ["state", "delivery", "owner_attribution_v2", "items", "0", "user_id"]) ==
               "U1"

      # A real retry would re-run a nondeterministic LLM; force a different
      # mapping and confirm the checkpoint wins so Canvas/notice/activation stay
      # consistent instead of flipping U1 -> U2 under an already-written Canvas.
      SystemsRuntime.put_env(:salix_meet, :test_flip_owner_id, "U2")

      assert {:ok, reused} =
               Delivery.prepare_summary_for_delivery(
                 id,
                 Map.put(state, "summary", clean),
                 claim
               )

      refute Map.has_key?(hd(reused["action_items"]), "owner_slack_id")

      assert {:ok, persisted, _etag} = Store.get(id)

      refute Map.has_key?(
               hd(persisted["state"]["summary"]["action_items"]),
               "owner_slack_id"
             )

      assert get_in(persisted, [
               "state",
               "delivery",
               "owner_attribution_v2",
               "items",
               "0",
               "user_id"
             ]) == "U1"
    end
  end

  describe "post-publication activation claims" do
    test "a terminal Canvas fallback activates only after durable full notes are visible", %{
      id: id
    } do
      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "status" => "done",
                   "delivery" => fallback_delivery(id, notes_visible: true)
                 }
               )

      assert {:ok, :activation, _doc, _etag, claim} =
               Store.claim_terminal_work(id, "node-a", now: 1_000)

      assert claim == %{"claim_node" => "node-a", "attempt_count" => 1}
      assert {:ok, completed, _etag} = Store.complete_activation(id, claim, :queued, now: 1_010)
      assert get_in(completed, ["state", "delivery", "activation", "status"]) == "queued"
      refute get_in(completed, ["state", "delivery", "published_at"])
    end

    test "activation retries are independently fenced and terminal completion is stable", %{
      id: id
    } do
      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "status" => "done",
                   "delivery" => %{
                     "status" => "published",
                     "published_at" => 1,
                     "activation" => %{
                       "status" => "pending",
                       "attempt_count" => 0,
                       "updated_at" => 1
                     }
                   }
                 }
               )

      assert {:ok, :activation, _doc, _etag, claim_1} =
               Store.claim_terminal_work(id, "node-a", now: 1_000, reclaim_after_ms: 100)

      assert claim_1 == %{"claim_node" => "node-a", "attempt_count" => 1}

      assert {:error, :not_claimable} =
               Store.claim_terminal_work(id, "node-b", now: 1_050, reclaim_after_ms: 100)

      assert {:ok, :activation, _doc, _etag, claim_2} =
               Store.claim_terminal_work(id, "node-b", now: 1_100, reclaim_after_ms: 100)

      assert claim_2 == %{"claim_node" => "node-b", "attempt_count" => 2}
      assert {:error, :fenced} = Store.complete_activation(id, claim_1, :queued, now: 1_110)

      assert {:ok, failed_doc, _etag} =
               Store.fail_activation_retrying(id, claim_2, "temporary", now: 1_120)

      assert get_in(failed_doc, ["state", "delivery", "activation", "status"]) == "failed"

      assert {:ok, :activation, _doc, _etag, claim_3} =
               Store.claim_terminal_work(id, "node-c", now: 1_130, reclaim_after_ms: 100)

      assert claim_3 == %{"claim_node" => "node-c", "attempt_count" => 3}

      assert {:ok, completed_doc, _etag} =
               Store.complete_activation(id, claim_3, :queued, now: 1_140)

      assert get_in(completed_doc, ["state", "delivery", "activation", "status"]) == "queued"
      assert get_in(completed_doc, ["state", "delivery", "activation", "attempt_count"]) == 3
      assert {:error, :not_claimable} = Store.claim_terminal_work(id, "node-d", now: 9_999)

      assert {:error, :fenced} =
               Store.fail_activation_retrying(id, claim_3, "late failure", now: 10_000)
    end

    test "legacy published records without an activation marker are not backfilled", %{id: id} do
      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "status" => "done",
                   "delivery" => %{"status" => "published", "published_at" => 1}
                 }
               )

      assert {:error, :not_claimable} = Store.claim_activation(id, "node-a", now: 1_000)
    end
  end

  describe "Meeting GenServer" do
    test "becomes leader and holds it; join is at-most-once", %{id: id} do
      {:ok, pid} = SalixMeet.Application.start_meeting(id, node: "node-a", interval_ms: 50)

      assert eventually(fn -> Meeting.leader?(id) end)

      assert {:ok, ts} = Meeting.join(id)
      assert is_integer(ts)
      assert [%{"id" => ^id}] = RuntimeDriver.calls()

      # The join wrote the state object outside the leader. Its next renewal
      # still holds leadership.
      SystemsRuntime.Proc.send(pid, :tick)
      assert Meeting.leader?(id)

      # Re-join is idempotent: same timestamp.
      assert {:ok, ^ts} = Meeting.join(id)
      assert [_] = RuntimeDriver.calls()

      # A competing node cannot claim while the leader's lease is live.
      {:ok, _doc, etag} = Store.get(id)
      assert {:error, {:held_by, "node-a", _}} = Store.claim_leader(id, "node-b", etag)
    end

    test "calendar meetings without pending_immediate_join are never auto-dispatched by leader, while immediate joins recover on leader restart",
         %{id: id} do
      cal_id = id <> "-cal"
      immediate_id = id <> "-imm"

      assert {:ok, _doc, _etag} =
               Store.create_once(cal_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "meet_url" => "https://meet.google.com/cal-enda-r01"
                 }
               )

      assert {:ok, _doc, _etag} =
               Store.create_once(immediate_id,
                 state: %{
                   "provider" => "comma",
                   "status" => "provisioning",
                   "meet_url" => "https://meet.google.com/imm-edia-t01",
                   "pending_immediate_join" => true
                 }
               )

      # Calendar meeting becomes leader, ticks, and never dispatches join.
      {:ok, cal_pid} =
        SalixMeet.Application.start_meeting(cal_id, node: "node-a", interval_ms: 50)

      assert eventually(fn -> Meeting.leader?(cal_id) end)
      SystemsRuntime.Proc.send(cal_pid, :tick)
      settle()
      assert RuntimeDriver.calls() == []

      # Immediate meeting starts leader after restart (no explicit request_join_async needed):
      # acquiring leadership dispatches JoinDispatch and clears pending_immediate_join.
      {:ok, _imm_pid} =
        SalixMeet.Application.start_meeting(immediate_id, node: "node-b", interval_ms: 50)

      assert eventually(fn ->
               case Store.get(immediate_id) do
                 {:ok, %{"state" => state}, _} ->
                   get_in(state, ["join_dispatch", "status"]) == "dispatched" and
                     not Map.has_key?(state, "pending_immediate_join")

                 _ ->
                   false
               end
             end)

      assert [%{"id" => ^immediate_id}] = RuntimeDriver.calls()
    end

    test "async immediate join failure and already_in_meeting converge to terminal failed and notify",
         %{id: id} do
      prev_notifier = SystemsRuntime.get_env(:salix_meet, :meeting_status_notifier_mod)
      start_supervised!(StatusNotifier)
      SystemsRuntime.put_env(:salix_meet, :meeting_status_notifier_mod, StatusNotifier)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_status_notifier_mod, prev_notifier)
      end)

      fail_id = id <> "-fail"
      dup_id = id <> "-dup"

      assert {:ok, _doc, _etag} =
               Store.create_once(fail_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_immediate_join" => true
                 }
               )

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_join_result,
        {:error, :no_meeting_runtime_available}
      )

      assert :ok = Meeting.request_join_async(fail_id)

      assert eventually(fn ->
               case Store.get(fail_id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "failed" and is_integer(state["left_at"]) and
                     not Map.has_key?(state, "pending_immediate_join")

                 _ ->
                   false
               end
             end)

      # Ordinary async join failures converge to terminal `failed` and let
      # `Delivery` publish once instead of emitting a duplicate direct notice.
      refute Enum.any?(StatusNotifier.events(), fn {mid, _state, _event} -> mid == fail_id end)

      assert {:ok, _doc, _etag} =
               Store.create_once(dup_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_immediate_join" => true
                 }
               )

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_join_result,
        {:abandoned, {:already_in_meeting, "mtg-existing"}}
      )

      assert :ok = Meeting.request_join_async(dup_id)

      assert eventually(fn ->
               case Store.get(dup_id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "failed" and state["error"] == "already_in_meeting" and
                     get_in(state, ["delivery", "status"]) == "skipped" and
                     is_integer(state["left_at"]) and
                     not Map.has_key?(state, "pending_immediate_join") and
                     not Map.has_key?(state, "pending_join_notice")

                 _ ->
                   false
               end
             end)

      assert eventually(fn ->
               Enum.any?(StatusNotifier.events(), fn {mid, _state, event} ->
                 mid == dup_id and event["status"] == "already_in_meeting"
               end)
             end)
    end

    test "P1-1: cancelled meeting during in-flight join issues compensating leave and skips pending trigger",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
      end)

      test_pid = SystemsRuntime.Proc.self()

      SystemsRuntime.put_env(:salix_meet, :meeting_test_join_result, fn _doc ->
        SystemsRuntime.Proc.send(test_pid, {:join_in_flight, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :release_join -> :ok
        end
      end)

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-p1-1",
                   "group_id" => "g-p1-1",
                   "status" => "provisioning",
                   "runtime_source" => "native_runtime",
                   "pending_immediate_join" => true,
                   "pending_trigger" => %{
                     "type" => "meeting_trigger",
                     "event_id" => "ev-cancelled"
                   }
                 }
               )

      assert :ok = Meeting.request_join_async(id)

      settle_receive({:join_in_flight, worker_pid})

      # Cancel the meeting while the runtime join call is still in flight.
      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(id, fn state ->
                 Map.put(state, "status", "cancelled")
               end)

      SystemsRuntime.Proc.send(worker_pid, :release_join)

      assert eventually(fn ->
               Enum.any?(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id))
             end)

      assert eventually(fn ->
               case Store.get(id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "cancelled" and
                     get_in(state, ["join_dispatch", "status"]) == "abandoned" and
                     not Map.has_key?(state, "pending_immediate_join") and
                     not Map.has_key?(state, "pending_trigger")

                 _ ->
                   false
               end
             end)
    end

    test "P1-2: Delivery.deliver_one resumes pending manual join under empty MeetingSup without starting calendar meetings",
         %{id: id} do
      manual_id = "#{id}-manual"
      cal_id = "#{id}-cal"

      stop_all_meetings()

      assert {:ok, _doc, _etag} =
               Store.create_once(manual_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_immediate_join" => true
                 }
               )

      assert {:ok, _doc, _etag} =
               Store.create_once(cal_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning"
                 }
               )

      _ = Delivery.deliver_one(manual_id)
      _ = Delivery.deliver_one(cal_id)

      assert eventually(fn ->
               case Store.get(manual_id) do
                 {:ok, %{"state" => state}, _} ->
                   get_in(state, ["join_dispatch", "status"]) == "dispatched" and
                     not Map.has_key?(state, "pending_immediate_join")

                 _ ->
                   false
               end
             end)

      assert {:ok, cal_doc, _} = Store.get(cal_id)
      assert cal_doc["join_requested_at"] == nil
      refute Enum.any?(RuntimeDriver.calls(), &(&1["id"] == cal_id))
    end

    test "P1-3: fenced worker does not overwrite active meeting and already_in_meeting notice retries until ok",
         %{id: id} do
      fenced_id = "#{id}-fenced"
      retry_id = "#{id}-retry-notice"

      prev_notifier = SystemsRuntime.get_env(:salix_meet, :meeting_status_notifier_mod)
      start_supervised!(StatusNotifier)
      SystemsRuntime.put_env(:salix_meet, :meeting_status_notifier_mod, StatusNotifier)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_status_notifier_mod, prev_notifier)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_notify_result)
      end)

      # Part A: stale worker fenced while another leader already moved the meeting to active/dispatched.
      test_pid = SystemsRuntime.Proc.self()

      SystemsRuntime.put_env(:salix_meet, :meeting_test_join_result, fn doc ->
        if doc["id"] == fenced_id do
          SystemsRuntime.Proc.send(test_pid, {:fenced_worker, SystemsRuntime.Proc.self()})

          SystemsRuntime.Proc.receive do
            :release_fenced -> {:error, :stale_timeout}
          end
        else
          {:abandoned, {:already_in_meeting, "mtg-live"}}
        end
      end)

      assert {:ok, _doc, _etag} =
               Store.create_once(fenced_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_immediate_join" => true
                 }
               )

      assert :ok = Meeting.request_join_async(fenced_id)

      settle_receive({:fenced_worker, fenced_worker})

      # Simulate new leader overtaking and succeeding while old worker was stalled.
      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(fenced_id, fn state ->
                 state
                 |> Map.put("status", "active")
                 |> Map.put("join_dispatch", %{
                   "status" => "dispatched",
                   "generation" => "newer-gen"
                 })
                 |> Map.delete("pending_immediate_join")
               end)

      SystemsRuntime.Proc.send(fenced_worker, :release_fenced)

      assert eventually(fn -> not Process.alive?(fenced_worker) end)

      assert {:ok, %{"state" => fenced_state}, _} = Store.get(fenced_id)
      assert fenced_state["status"] == "active"
      assert get_in(fenced_state, ["join_dispatch", "status"]) == "dispatched"
      refute Enum.any?(StatusNotifier.events(), fn {mid, _, _} -> mid == fenced_id end)

      # Part B: already_in_meeting notice fails transiently, retains pending_join_notice, retries to :ok.
      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_notify_result,
        {:error, :transient_slack_error}
      )

      assert {:ok, _doc, _etag} =
               Store.create_once(retry_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_immediate_join" => true
                 }
               )

      assert :ok = Meeting.request_join_async(retry_id)

      assert eventually(fn ->
               case Store.get(retry_id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "failed" and
                     state["error"] == "already_in_meeting" and
                     is_map(state["pending_join_notice"]) and
                     Enum.any?(StatusNotifier.events(), fn {mid, _, ev} ->
                       mid == retry_id and ev["status"] == "already_in_meeting"
                     end)

                 _ ->
                   false
               end
             end)

      # Now allow notifier to succeed and trigger retry.
      SystemsRuntime.put_env(:salix_meet, :meeting_test_notify_result, :ok)
      assert :ok = Meeting.request_join_async(retry_id)

      assert eventually(fn ->
               case Store.get(retry_id) do
                 {:ok, %{"state" => state}, _} ->
                   not Map.has_key?(state, "pending_join_notice")

                 _ ->
                   false
               end
             end)
    end

    test "P1-4: crash recovery converges abandoned immediate join to terminal failed and delivers already_in_meeting notice",
         %{id: id} do
      prev_notifier = SystemsRuntime.get_env(:salix_meet, :meeting_status_notifier_mod)
      start_supervised!(StatusNotifier)
      SystemsRuntime.put_env(:salix_meet, :meeting_status_notifier_mod, StatusNotifier)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_status_notifier_mod, prev_notifier)
      end)

      # Simulate crash right after JoinDispatch wrote status=abandoned before terminalization.
      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "status" => "joining",
                   "pending_immediate_join" => true,
                   "join_dispatch" => %{
                     "status" => "abandoned",
                     "last_error" => "{:already_in_meeting, \"mtg-existing\"}"
                   }
                 }
               )

      assert :ok = Meeting.request_join_async(id)

      assert eventually(fn ->
               case Store.get(id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "failed" and
                     state["error"] == "already_in_meeting" and
                     get_in(state, ["delivery", "status"]) == "skipped" and
                     not Map.has_key?(state, "pending_immediate_join") and
                     not Map.has_key?(state, "pending_join_notice")

                 _ ->
                   false
               end
             end)

      assert eventually(fn ->
               Enum.any?(StatusNotifier.events(), fn {mid, _state, ev} ->
                 mid == id and ev["status"] == "already_in_meeting"
               end)
             end)
    end

    test "Round 3 #1 & #2b: active/processing meetings and user-cancelled abandoned dispatches are never marked failed",
         %{id: id} do
      active_id = "#{id}-active"
      cancelled_id = "#{id}-cancelled-abandoned"

      assert {:ok, _doc, _etag} =
               Store.create_once(active_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "active",
                   "pending_immediate_join" => true,
                   "join_dispatch" => %{
                     "status" => "abandoned",
                     "last_error" => "{:already_in_meeting, \"mtg-other\"}"
                   }
                 }
               )

      assert :ok = Meeting.request_join_async(active_id)

      assert eventually(fn ->
               case Store.get(active_id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "active" and
                     not Map.has_key?(state, "pending_immediate_join") and
                     not Map.has_key?(state, "pending_join_notice")

                 _ ->
                   false
               end
             end)

      assert {:ok, _doc, _etag} =
               Store.create_once(cancelled_id,
                 state: %{
                   "provider" => "slack",
                   "status" => "joining",
                   "pending_immediate_join" => true,
                   "join_dispatch" => %{
                     "status" => "abandoned",
                     "last_error" => ":cancelled_by_user"
                   }
                 }
               )

      assert :ok = Meeting.request_join_async(cancelled_id)

      assert eventually(fn ->
               case Store.get(cancelled_id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "joining" and
                     not Map.has_key?(state, "pending_immediate_join")

                 _ ->
                   false
               end
             end)
    end

    test "Round 3 #2a: Delivery.deliver_one under empty MeetingSup recovers terminal pending_join_notice without running join",
         %{id: id} do
      prev_notifier = SystemsRuntime.get_env(:salix_meet, :meeting_status_notifier_mod)
      start_supervised!(StatusNotifier)
      SystemsRuntime.put_env(:salix_meet, :meeting_status_notifier_mod, StatusNotifier)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_status_notifier_mod, prev_notifier)
      end)

      stop_all_meetings()

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "status" => "failed",
                   "error" => "already_in_meeting",
                   "delivery" => %{
                     "status" => "skipped",
                     "skipped_reason" => "already_in_meeting"
                   },
                   "pending_join_notice" => %{
                     "type" => "status",
                     "status" => "already_in_meeting"
                   }
                 }
               )

      assert :not_claimable = Delivery.deliver_one(id)

      assert eventually(fn ->
               case Store.get(id) do
                 {:ok, %{"state" => state}, _} ->
                   not Map.has_key?(state, "pending_join_notice") and
                     Enum.any?(StatusNotifier.events(), fn {mid, _s, ev} ->
                       mid == id and ev["status"] == "already_in_meeting"
                     end)

                 _ ->
                   false
               end
             end)

      refute Enum.any?(RuntimeDriver.calls(), &(&1["id"] == id))
    end

    test "Round 3 #5b: append_pending_trigger preserves concurrent triggers and removes only delivered key",
         %{id: id} do
      trig_a = %{"type" => "meeting_trigger", "event_id" => "ev-a", "text" => "first"}
      trig_b = %{"type" => "meeting_trigger", "event_id" => "ev-b", "text" => "second"}

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_triggers" => [trig_a]
                 }
               )

      assert {:ok, updated} = Meeting.append_pending_trigger(id, trig_b)
      assert Enum.map(Meeting.pending_triggers(updated), & &1["event_id"]) == ["ev-a", "ev-b"]

      # Duplicate event_id is deduplicated.
      assert {:ok, deduped} = Meeting.append_pending_trigger(id, trig_b)
      assert Enum.map(Meeting.pending_triggers(deduped), & &1["event_id"]) == ["ev-a", "ev-b"]
    end

    test "Round 3 #6: pending_compensating_leave retries transiently failed leave via Delivery.deliver_one until ok",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_leave_result,
        {:error, :transient_network}
      )

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
      end)

      test_pid = SystemsRuntime.Proc.self()

      SystemsRuntime.put_env(:salix_meet, :meeting_test_join_result, fn _doc ->
        SystemsRuntime.Proc.send(test_pid, {:join_in_flight_r3, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :release_join_r3 -> :ok
        end
      end)

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-r3-6",
                   "group_id" => "g-r3-6",
                   "status" => "provisioning",
                   "runtime_source" => "native_runtime",
                   "pending_immediate_join" => true
                 }
               )

      assert :ok = Meeting.request_join_async(id)
      settle_receive({:join_in_flight_r3, worker_pid})

      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(id, fn state ->
                 state
                 |> Map.put("status", "cancelled")
                 |> Map.put("delivery", %{"status" => "published", "published_at" => 1})
               end)

      SystemsRuntime.Proc.send(worker_pid, :release_join_r3)

      # First compensating leave fails transiently -> pending_compensating_leave token stays set.
      assert eventually(fn ->
               length(CompensatingDispatch.leave_calls()) == 1 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     is_binary(state["pending_compensating_leave"]) and
                       state["pending_compensating_leave"] != "" and
                       not Map.has_key?(state, "pending_immediate_join")

                   _ ->
                     false
                 end
             end)

      # Simulate pod restart (empty MeetingSup), recover runtime leave -> Delivery.deliver_one retries and clears flag.
      stop_all_meetings()
      SystemsRuntime.put_env(:salix_meet, :meeting_test_leave_result, :ok)

      assert :not_claimable = Delivery.deliver_one(id)

      assert eventually(fn ->
               length(CompensatingDispatch.leave_calls()) == 2 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     not Map.has_key?(state, "pending_compensating_leave")

                   _ ->
                     false
                 end
             end)
    end

    test "Round 4 P1-1: Delivery.deliver_one compensates terminal + dispatching crash without pending_compensating_leave and marks abandoned",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_test_leave_result, :ok)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
      end)

      stop_all_meetings()

      # Persisted state: cancelled + join_dispatch dispatching, WITHOUT pending_compensating_leave.
      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-r4-1",
                   "group_id" => "g-r4-1",
                   "status" => "cancelled",
                   "runtime_source" => "native_runtime",
                   "delivery" => %{"status" => "published", "published_at" => 1},
                   "join_dispatch" => %{
                     "status" => "dispatching",
                     "generation" => "crashed-gen",
                     "attempt_count" => 1
                   }
                 }
               )

      assert :not_claimable = Delivery.deliver_one(id)

      assert eventually(fn ->
               Enum.any?(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     get_in(state, ["join_dispatch", "status"]) == "abandoned" and
                       not Map.has_key?(state, "pending_compensating_leave")

                   _ ->
                     false
                 end
             end)
    end

    test "Round 4 P1-2: 5th failed checkpoint_join_dispatch does not overwrite active, processing, or cancelled meeting",
         %{id: id} do
      for status <- ~w(active processing cancelled) do
        mid = "#{id}-#{status}"
        gen = "gen-5-#{status}"

        assert {:ok, _doc, _etag} =
                 Store.create_once(mid,
                   state: %{
                     "provider" => "slack",
                     "status" => status,
                     "join_dispatch" => %{
                       "status" => "dispatching",
                       "generation" => gen,
                       "attempt_count" => 5
                     }
                   }
                 )

        assert {:ok, updated_doc, _etag} =
                 Store.checkpoint_join_dispatch(mid, gen, {:failed, :timeout})

        assert updated_doc["state"]["status"] == status
        assert get_in(updated_doc, ["state", "join_dispatch", "status"]) == "failed"
      end
    end

    test "Round 4 P1-3: JoinDispatch returning {:error, :abandoned} converges non-terminal already_in_meeting instead of stranding provisioning",
         %{id: id} do
      prev_notifier = SystemsRuntime.get_env(:salix_meet, :meeting_status_notifier_mod)
      start_supervised!(StatusNotifier)
      SystemsRuntime.put_env(:salix_meet, :meeting_status_notifier_mod, StatusNotifier)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_status_notifier_mod, prev_notifier)
      end)

      # Pre-state: status=provisioning, pending_immediate_join=true, join_dispatch=pending,
      # but calendar_autojoin_abandoned_at is set so JoinDispatch.run returns {:error, :abandoned}
      # while last_error indicates already_in_meeting.
      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_immediate_join" => true,
                   "calendar_autojoin_abandoned_at" => 1_000,
                   "join_dispatch" => %{
                     "status" => "pending",
                     "last_error" => "{:already_in_meeting, \"mtg-existing\"}"
                   }
                 }
               )

      assert :ok = Meeting.request_join_async(id)

      assert eventually(fn ->
               case Store.get(id) do
                 {:ok, %{"state" => state}, _} ->
                   state["status"] == "failed" and
                     state["error"] == "already_in_meeting" and
                     not Map.has_key?(state, "pending_immediate_join") and
                     not Map.has_key?(state, "pending_join_notice")

                 _ ->
                   false
               end
             end)

      assert eventually(fn ->
               Enum.any?(StatusNotifier.events(), fn {mid, _s, ev} ->
                 mid == id and ev["status"] == "already_in_meeting"
               end)
             end)
    end

    test "Round 4 P1-4: append_pending_trigger returns {:error, :too_many_pending_triggers} at cap without evicting older triggers",
         %{id: id} do
      initial =
        for i <- 1..16 do
          %{"type" => "meeting_trigger", "event_id" => "ev-#{i}"}
        end

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "status" => "provisioning",
                   "pending_triggers" => initial
                 }
               )

      # Duplicate of an existing key is still accepted as idempotent no-op.
      assert {:ok, _state} =
               Meeting.append_pending_trigger(id, %{
                 "type" => "meeting_trigger",
                 "event_id" => "ev-1"
               })

      # 17th distinct trigger is rejected without evicting ev-1..ev-16.
      assert {:error, :too_many_pending_triggers} =
               Meeting.append_pending_trigger(id, %{
                 "type" => "meeting_trigger",
                 "event_id" => "ev-17"
               })

      assert {:ok, %{"state" => state}, _} = Store.get(id)
      keys = Enum.map(Meeting.pending_triggers(state), & &1["event_id"])
      assert length(keys) == 16
      assert hd(keys) == "ev-1"
      assert List.last(keys) == "ev-16"
    end

    test "Round 5 P1-1: fenced late join success on cancelled meeting triggers compensating leave",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_test_leave_result, {:error, :not_found})

      test_pid = self()

      SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc ->
        send(test_pid, {:r5_join_blocked, self()})

        receive do
          :release_r5_join -> {:ok, %{"status" => "joining"}}
        end
      end)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
      end)

      stop_all_meetings()

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-r5-1",
                   "group_id" => "g-r5-1",
                   "status" => "provisioning",
                   "runtime_source" => "native_runtime",
                   "pending_immediate_join" => true
                 }
               )

      assert :ok = Meeting.request_join_async(id)
      assert {:r5_join_blocked, worker_pid} = settle_receive({:r5_join_blocked, _})

      on_exit(fn ->
        if Process.alive?(worker_pid), do: send(worker_pid, :release_r5_join)
      end)

      # User cancels while old worker is blocked in runtime join; leader restarts.
      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(id, fn current ->
                 Map.put(current, "status", "cancelled")
               end)

      stop_all_meetings()

      # New leader sees cancelled + dispatching, calls leave (:not_found), marks abandoned.
      assert :ok = Meeting.request_join_async(id)

      assert eventually(fn ->
               Enum.count(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) == 1 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     get_in(state, ["join_dispatch", "status"]) == "abandoned"

                   _ ->
                     false
                 end
             end)

      # Release old worker: runtime join returns :ok, checkpoint hits :fenced on terminal
      # meeting, so it compensates with a second leave and clears pending_compensating_leave.
      SystemsRuntime.put_env(:salix_meet, :meeting_test_leave_result, :ok)
      send(worker_pid, :release_r5_join)

      assert eventually(fn ->
               Enum.count(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) == 2 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     state["status"] == "cancelled" and
                       not Map.has_key?(state, "pending_compensating_leave")

                   _ ->
                     false
                 end
             end)
    end

    test "Round 6: stale dispatching compensating leave does not clear newer compensating token written concurrently",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)

      test_pid = self()
      leave_seq = :atomics.new(1, signed: false)

      SystemsRuntime.put_env(:salix_meet, :meeting_test_leave_result, fn _payload ->
        case :atomics.add_get(leave_seq, 1, 1) do
          1 ->
            send(test_pid, {:r6_first_leave_blocked, self()})

            receive do
              :release_r6_first_leave -> {:error, :not_found}
            end

          2 ->
            {:error, :transient_network}

          _ ->
            :ok
        end
      end)

      SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc ->
        send(test_pid, {:r6_join_blocked, self()})

        receive do
          :release_r6_join -> {:ok, %{"status" => "joining"}}
        end
      end)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
      end)

      stop_all_meetings()

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-r6",
                   "group_id" => "g-r6",
                   "status" => "provisioning",
                   "runtime_source" => "native_runtime",
                   "pending_immediate_join" => true
                 }
               )

      assert :ok = Meeting.request_join_async(id)
      assert {:r6_join_blocked, join_worker_pid} = settle_receive({:r6_join_blocked, _})

      on_exit(fn ->
        if Process.alive?(join_worker_pid), do: send(join_worker_pid, :release_r6_join)
      end)

      # Cancel while old join is in flight, then restart leader so new leader probes cancelled + dispatching.
      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(id, fn current ->
                 current
                 |> Map.put("status", "cancelled")
                 |> Map.put("delivery", %{"status" => "published", "published_at" => 1})
               end)

      stop_all_meetings()
      assert :ok = Meeting.request_join_async(id)

      assert {:r6_first_leave_blocked, first_leave_pid} =
               settle_receive({:r6_first_leave_blocked, _})

      on_exit(fn ->
        if Process.alive?(first_leave_pid), do: send(first_leave_pid, :release_r6_first_leave)
      end)

      # While first leave (observed_token == nil) is paused before clear, old join succeeds,
      # writes abandoned + new compensating token, and its compensating leave transiently fails.
      send(join_worker_pid, :release_r6_join)

      assert eventually(fn ->
               Enum.count(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) == 2 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     get_in(state, ["join_dispatch", "status"]) == "abandoned" and
                       is_binary(state["pending_compensating_leave"]) and
                       state["pending_compensating_leave"] != ""

                   _ ->
                     false
                 end
             end)

      {:ok, %{"state" => %{"pending_compensating_leave" => new_token}}, _} = Store.get(id)

      # Release first leave (:not_found) and wait for its worker to exit after clear CAS.
      first_ref = Process.monitor(first_leave_pid)
      send(first_leave_pid, :release_r6_first_leave)

      assert {:DOWN, ^first_ref, :process, ^first_leave_pid, _} =
               settle_receive({:DOWN, ^first_ref, :process, ^first_leave_pid, _})

      # The stale clear CAS must NOT delete the newer compensating token.
      assert {:ok, %{"state" => state_after_stale_clear}, _} = Store.get(id)
      assert state_after_stale_clear["pending_compensating_leave"] == new_token

      # Next Delivery.deliver_one sweep retries compensating leave and clears the token on :ok.
      stop_all_meetings()
      assert :not_claimable = Delivery.deliver_one(id)

      assert eventually(fn ->
               Enum.count(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) == 3 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     not Map.has_key?(state, "pending_compensating_leave")

                   _ ->
                     false
                 end
             end)
    end

    test "Round 7: terminal checkpoint atomically persists token on abandoned join_dispatch and leader scan aborts on Store.get failure",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)

      # When expected_token == nil (leader scan), a Store.get failure must return the error
      # without falling back to an empty state or issuing a leave.
      assert {:error, :not_found} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(
                 "#{id}-missing",
                 %{"state" => %{"status" => "cancelled", "runtime_source" => "native_runtime"}}
               )

      assert CompensatingDispatch.leave_calls() == []

      test_pid = self()
      leave_seq = :atomics.new(1, signed: false)

      SystemsRuntime.put_env(:salix_meet, :meeting_test_leave_result, fn _payload ->
        case :atomics.add_get(leave_seq, 1, 1) do
          1 -> {:error, :not_found}
          2 -> {:error, :transient_network}
          _ -> :ok
        end
      end)

      SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc ->
        send(test_pid, {:r7_join_blocked, self()})

        receive do
          :release_r7_join -> {:ok, %{"status" => "joining"}}
        end
      end)

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
      end)

      stop_all_meetings()

      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-r7",
                   "group_id" => "g-r7",
                   "status" => "provisioning",
                   "runtime_source" => "native_runtime",
                   "pending_immediate_join" => true
                 }
               )

      assert :ok = Meeting.request_join_async(id)
      assert {:r7_join_blocked, join_worker_pid} = settle_receive({:r7_join_blocked, _})

      on_exit(fn ->
        if Process.alive?(join_worker_pid), do: send(join_worker_pid, :release_r7_join)
      end)

      # Cancel while old join is in flight; new leader probes cancelled + dispatching, gets :not_found,
      # and marks join_dispatch abandoned (with no pending_compensating_leave).
      assert {:ok, _doc, _etag} =
               Store.update_state_retrying(id, fn current ->
                 current
                 |> Map.put("status", "cancelled")
                 |> Map.put("delivery", %{"status" => "published", "published_at" => 1})
               end)

      stop_all_meetings()
      assert :ok = Meeting.request_join_async(id)

      assert eventually(fn ->
               Enum.count(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) == 1 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     get_in(state, ["join_dispatch", "status"]) == "abandoned" and
                       not Map.has_key?(state, "pending_compensating_leave")

                   _ ->
                     false
                 end
             end)

      # Release old join worker: even though join_dispatch is already abandoned, Store.checkpoint_join_dispatch
      # atomically persists comp_token in its single CAS, and transient leave failure retains comp_token.
      send(join_worker_pid, :release_r7_join)

      assert eventually(fn ->
               Enum.count(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) == 2 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     get_in(state, ["join_dispatch", "status"]) == "abandoned" and
                       is_binary(state["pending_compensating_leave"]) and
                       state["pending_compensating_leave"] != ""

                   _ ->
                     false
                 end
             end)

      # Next Delivery.deliver_one sweep retries leave (:ok) and clears comp_token.
      stop_all_meetings()
      assert :not_claimable = Delivery.deliver_one(id)

      assert eventually(fn ->
               Enum.count(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == id)) == 3 and
                 case Store.get(id) do
                   {:ok, %{"state" => state}, _} ->
                     not Map.has_key?(state, "pending_compensating_leave")

                   _ ->
                     false
                 end
             end)
    end

    test "Round 8: terminal checkpoint preserves last_terminal_doc across CAS retry read failure and runs best-effort leave without clearing existing token",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_test_leave_result, :ok)
      SystemsRuntime.put_env(:salix_store, :s3_backend, TerminalCheckpointFaultS3)

      on_exit(fn ->
        TerminalCheckpointFaultS3.disarm()
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
      end)

      # 1. Direct Store.checkpoint_join_dispatch: first cas_put returns :lost,
      # recursive get returns {:error, :s3_read_failed} -> returns terminal_checkpoint_failed with last_terminal_doc.
      assert {:ok, _doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-r8",
                   "group_id" => "g-r8",
                   "status" => "cancelled",
                   "runtime_source" => "native_runtime",
                   "pending_compensating_leave" => "existing-token-a",
                   "join_dispatch" => %{"status" => "abandoned", "generation" => "old-gen"}
                 }
               )

      TerminalCheckpointFaultS3.arm()

      assert {:error,
              {:terminal_checkpoint_failed, %{"state" => %{"status" => "cancelled"}},
               :s3_read_failed}} =
               Store.checkpoint_join_dispatch(id, "stale-gen", :dispatched)

      assert {:ok, %{"state" => state_a}, _} = Store.get(id)
      assert state_a["pending_compensating_leave"] == "existing-token-a"

      # 2. Full JoinDispatch.run: invokes best-effort leave and preserves existing token in store.
      mid = "#{id}-run"

      assert {:ok, _doc, _etag} =
               Store.create_once(mid,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-r8",
                   "group_id" => "g-r8",
                   "status" => "provisioning",
                   "runtime_source" => "native_runtime",
                   "pending_immediate_join" => true
                 }
               )

      SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc ->
        assert {:ok, _doc, _etag} =
                 Store.update_state_retrying(mid, fn current ->
                   current
                   |> Map.put("status", "cancelled")
                   |> Map.put("pending_compensating_leave", "existing-token-b")
                   |> Map.put("join_dispatch", %{
                     "status" => "abandoned",
                     "generation" => "other-leader"
                   })
                 end)

        TerminalCheckpointFaultS3.arm()
        {:ok, %{"status" => "joining"}}
      end)

      assert {:error, {:join_dispatch_checkpoint_failed, :s3_read_failed}} =
               SalixMeet.JoinDispatch.run(mid)

      assert Enum.any?(CompensatingDispatch.leave_calls(), &(&1["meeting_id"] == mid))
      assert {:ok, %{"state" => state_b}, _} = Store.get(mid)
      assert state_b["pending_compensating_leave"] == "existing-token-b"
    end

    test "pending_compensating_leave clears after 60s grace when leave returns :runtime_unreachable and session_status is :unavailable",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_leave_result,
        {:error, :runtime_unreachable}
      )

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_session_status_result,
        {:ok, :unavailable}
      )

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_session_status_result)
      end)

      assert {:ok, doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-unreach",
                   "group_id" => "g-unreach",
                   "status" => "cancelled",
                   "runtime_source" => "native_runtime",
                   "pending_compensating_leave" => "tok-unreachable",
                   "join_dispatch" => %{"status" => "abandoned", "generation" => "gen-u"}
                 }
               )

      assert Meeting.pending_join_work?(doc)

      # First attempt records compensating_leave_unreachable_since and keeps the token within grace.
      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc)

      assert {:ok, doc1, _} = Store.get(id)
      assert doc1["state"]["pending_compensating_leave"] == "tok-unreachable"
      first_since = doc1["state"]["compensating_leave_unreachable_since"]
      assert is_integer(first_since)
      assert Meeting.pending_join_work?(doc1)

      # Still within 60s grace: token remains and original timestamp is preserved.
      SystemsClock.advance(30_000)

      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc1)

      assert {:ok, doc2, _} = Store.get(id)
      assert doc2["state"]["pending_compensating_leave"] == "tok-unreachable"
      assert doc2["state"]["compensating_leave_unreachable_since"] == first_since
      assert Meeting.pending_join_work?(doc2)

      # Past 60s grace: clears pending_compensating_leave and unreachable_since by token CAS.
      SystemsClock.advance(31_000)
      assert :ok = SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc2)

      assert {:ok, doc3, _} = Store.get(id)
      refute Map.has_key?(doc3["state"], "pending_compensating_leave")
      refute Map.has_key?(doc3["state"], "compensating_leave_unreachable_since")
      refute Meeting.pending_join_work?(doc3)

      # When session_status answers {:ok, :none}, clears immediately without waiting 60s.
      mid_none = "#{id}-none"

      assert {:ok, doc_none, _etag} =
               Store.create_once(mid_none,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-unreach",
                   "group_id" => "g-unreach",
                   "status" => "cancelled",
                   "runtime_source" => "native_runtime",
                   "pending_compensating_leave" => "tok-none",
                   "join_dispatch" => %{"status" => "abandoned", "generation" => "gen-n"}
                 }
               )

      SystemsRuntime.put_env(:salix_meet, :meeting_test_session_status_result, {:ok, :none})
      assert :ok = SalixMeet.JoinDispatch.compensate_terminal_join_leave(mid_none, doc_none)

      assert {:ok, doc_none_after, _} = Store.get(mid_none)
      refute Map.has_key?(doc_none_after["state"], "pending_compensating_leave")
      refute Meeting.pending_join_work?(doc_none_after)
    end

    test ":live probe resets compensating_leave_unreachable_since so grace requires 60s continuous unreachability",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_leave_result,
        {:error, :runtime_unreachable}
      )

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_session_status_result,
        {:ok, :unavailable}
      )

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_session_status_result)
      end)

      assert {:ok, doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-live-reset",
                   "group_id" => "g-live-reset",
                   "status" => "cancelled",
                   "runtime_source" => "native_runtime",
                   "pending_compensating_leave" => "tok-live-reset",
                   "join_dispatch" => %{"status" => "abandoned", "generation" => "gen-lr"}
                 }
               )

      # t=0s: both leave and session_status unavailable -> records initial since.
      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc)

      assert {:ok, doc_t0, _} = Store.get(id)
      t0_since = doc_t0["state"]["compensating_leave_unreachable_since"]
      assert is_integer(t0_since)
      assert doc_t0["state"]["pending_compensating_leave"] == "tok-live-reset"

      # t=59s: leave unreachable but session_status probes :live -> resets since, keeps token.
      SystemsClock.advance(59_000)
      SystemsRuntime.put_env(:salix_meet, :meeting_test_session_status_result, {:ok, :live})

      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc_t0)

      assert {:ok, doc_t59, _} = Store.get(id)
      assert doc_t59["state"]["pending_compensating_leave"] == "tok-live-reset"
      refute Map.has_key?(doc_t59["state"], "compensating_leave_unreachable_since")

      # t=61s: double-unreachable again -> MUST keep token and start a fresh 60s window.
      SystemsClock.advance(2_000)

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_session_status_result,
        {:ok, :unavailable}
      )

      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc_t59)

      assert {:ok, doc_t61, _} = Store.get(id)
      assert doc_t61["state"]["pending_compensating_leave"] == "tok-live-reset"
      t61_since = doc_t61["state"]["compensating_leave_unreachable_since"]
      assert is_integer(t61_since)
      assert t61_since >= t0_since + 61

      # t=120s (59s continuous): still retained.
      SystemsClock.advance(59_000)

      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc_t61)

      assert {:ok, doc_t120, _} = Store.get(id)
      assert doc_t120["state"]["pending_compensating_leave"] == "tok-live-reset"

      # t=121s (60s continuous): atomically clears token and unreachable_since.
      SystemsClock.advance(1_000)
      assert :ok = SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc_t120)

      assert {:ok, doc_t121, _} = Store.get(id)
      refute Map.has_key?(doc_t121["state"], "pending_compensating_leave")
      refute Map.has_key?(doc_t121["state"], "compensating_leave_unreachable_since")
      refute Meeting.pending_join_work?(doc_t121)
    end

    test "stale unreachable worker does not write back old since or clear token after concurrent :live reset",
         %{id: id} do
      prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
      start_supervised!(CompensatingDispatch)
      SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CompensatingDispatch)

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_leave_result,
        {:error, :runtime_unreachable}
      )

      SystemsRuntime.put_env(
        :salix_meet,
        :meeting_test_session_status_result,
        {:ok, :unavailable}
      )

      on_exit(fn ->
        restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_leave_result)
        SystemsRuntime.delete_env(:salix_meet, :meeting_test_session_status_result)
      end)

      assert {:ok, doc, _etag} =
               Store.create_once(id,
                 state: %{
                   "provider" => "slack",
                   "tenant_id" => "t-race-since",
                   "group_id" => "g-race-since",
                   "status" => "cancelled",
                   "runtime_source" => "native_runtime",
                   "pending_compensating_leave" => "tok-race-since",
                   "join_dispatch" => %{"status" => "abandoned", "generation" => "gen-rs"}
                 }
               )

      # t=0s: record initial since.
      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc)

      assert {:ok, doc_t0, _} = Store.get(id)
      t0_since = doc_t0["state"]["compensating_leave_unreachable_since"]
      assert is_integer(t0_since)

      # t=60s: worker A observes t0_since, probes session_status, and pauses before CAS write.
      SystemsClock.advance(60_000)
      test_pid = self()
      probe_seq = :atomics.new(1, signed: false)

      SystemsRuntime.put_env(:salix_meet, :meeting_test_session_status_result, fn _payload ->
        case :atomics.add_get(probe_seq, 1, 1) do
          1 ->
            send(test_pid, {:worker_a_paused, self()})

            receive do
              :release_worker_a -> {:ok, :unavailable}
            end

          2 ->
            {:ok, :live}

          _ ->
            {:ok, :unavailable}
        end
      end)

      task_a =
        Task.async(fn ->
          SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc_t0)
        end)

      assert {:worker_a_paused, worker_a_pid} = settle_receive({:worker_a_paused, _})

      on_exit(fn ->
        if Process.alive?(worker_a_pid), do: send(worker_a_pid, :release_worker_a)
      end)

      # t=65s: worker B probes :live and clears compensating_leave_unreachable_since.
      SystemsClock.advance(5_000)

      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc_t0)

      assert {:ok, doc_t65, _} = Store.get(id)
      refute Map.has_key?(doc_t65["state"], "compensating_leave_unreachable_since")
      assert doc_t65["state"]["pending_compensating_leave"] == "tok-race-since"

      # Release worker A: its CAS sees since != observed_since, so it neither clears token nor writes stale since.
      send(worker_a_pid, :release_worker_a)
      assert {:error, :runtime_unreachable} = settled_await(task_a)

      assert {:ok, doc_after_a, _} = Store.get(id)
      refute Map.has_key?(doc_after_a["state"], "compensating_leave_unreachable_since")
      assert doc_after_a["state"]["pending_compensating_leave"] == "tok-race-since"

      # t=120s: next unreachable probe starts a fresh 60s window at t0_since + 120 instead of clearing early.
      SystemsClock.advance(55_000)

      assert {:error, :runtime_unreachable} =
               SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc_after_a)

      assert {:ok, doc_t120, _} = Store.get(id)
      assert doc_t120["state"]["pending_compensating_leave"] == "tok-race-since"
      assert doc_t120["state"]["compensating_leave_unreachable_since"] == t0_since + 120
    end
  end

  defp fallback_delivery(meeting_id, opts) do
    part_status = Keyword.get(opts, :part_status, "created")
    text = "*Meeting summary*\n\nComplete fallback notes"
    content_sha256 = Crypto.hex(text)
    event_type = FallbackMessageManifest.part_event_type(meeting_id, 1)
    message_ts = if part_status == "created", do: "111.222", else: ""

    blocks = [
      %{
        "type" => "section",
        "block_id" => "comma_meeting_fallback_#{binary_part(content_sha256, 0, 16)}_1",
        "text" => %{"type" => "mrkdwn", "text" => text, "verbatim" => true}
      }
    ]

    blocks_sha256 = Crypto.hex(Jason.encode!(blocks))

    part = %{
      "index" => 1,
      "part_count" => 1,
      "kind" => "canvas_failure",
      "content_kind" => "summary_fallback_v1",
      "content_sha256" => content_sha256,
      "text" => text,
      "blocks" => blocks,
      "blocks_sha256" => blocks_sha256,
      "event_type" => event_type,
      "metadata" => %{
        "event_type" => event_type,
        "event_payload" => %{
          "meeting_id" => meeting_id,
          "kind" => "canvas_failure",
          "content_kind" => "summary_fallback_v1",
          "content_sha256" => content_sha256,
          "part_index" => 1,
          "part_count" => 1
        }
      },
      "status" => part_status,
      "started_at" => 1,
      "post_attempts" => 1,
      "reconcile_attempts" => 0
    }

    part =
      if part_status == "created" do
        part
        |> Map.put("message_ts", message_ts)
        |> Map.put("confirmed_content_sha256", content_sha256)
        |> Map.put("provider_payload_sha256", blocks_sha256)
        |> Map.put("content_proof", "exact_blocks")
      else
        part
      end

    manifest = %{
      "version" => 1,
      "content_kind" => "summary_fallback_v1",
      "content_sha256" => content_sha256,
      "part_count" => 1,
      "status" => if(part_status == "created", do: "confirmed", else: "posting"),
      "parts" => [part]
    }

    delivery = %{
      "status" => "failed_terminal",
      "failure_kind" => "canvas_unavailable",
      "summary_message_ts" => message_ts,
      "summary_message_kind" => "canvas_failure",
      "message_post" => part,
      "fallback_message_manifest" => manifest,
      "activation" => %{"status" => "pending", "attempt_count" => 0, "updated_at" => 1}
    }

    if Keyword.get(opts, :notes_visible, false) do
      Map.put(delivery, "notes_delivery", %{
        "status" => "visible",
        "surface" => "message_fallback",
        "kind" => "summary_fallback",
        "message_ts" => message_ts,
        "manifest_content_sha256" => content_sha256,
        "part_count" => 1
      })
    else
      delivery
    end
  end

  defp derivation_context do
    %{
      "version" => 2,
      "source" => "calibrated",
      "transcript" => "[00:00:00] Alice: ship the release",
      "captions_transcript" => "[00:00] Alice: ship release",
      "asr_transcript" => "[00:00:00] Unknown: ship the release",
      "duration_seconds" => 120
    }
  end

  defp summary_derivation_marker(summary, context, state \\ %{}) do
    %{
      "version" => 2,
      "kind" => "meeting_summary",
      "input_fingerprint" => summary_source_fingerprint(state, context),
      "canonical_fingerprint" =>
        SalixMeet.OwnerAttributionSnapshot.fingerprint(context["transcript"]),
      "captions_fingerprint" =>
        SalixMeet.OwnerAttributionSnapshot.fingerprint(context["captions_transcript"]),
      "asr_fingerprint" =>
        SalixMeet.OwnerAttributionSnapshot.fingerprint(context["asr_transcript"]),
      "summary_fingerprint" => SalixMeet.OwnerAttributionSnapshot.fingerprint(summary)
    }
  end

  defp summary_source_fingerprint(state, context) do
    artifacts = stringify(state["artifacts"] || %{})

    SalixMeet.OwnerAttributionSnapshot.fingerprint(%{
      "title" => String.trim(to_string(state["title"] || "")),
      "meeting_agent_id" => String.trim(to_string(state["meeting_agent_id"] || "")),
      "captions" => List.wrap(state["captions"]),
      "chats" => List.wrap(state["chats"]),
      "artifacts" => Map.take(artifacts, ~w(audio transcript)),
      "joined_at" => state["joined_at"],
      "left_at" => state["left_at"],
      "duration_seconds" => context["duration_seconds"] || 0
    })
  end

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  # Settles until the condition holds; it fails on clock time if it never does.
  defp eventually(fun, _retries \\ nil), do: settle_until(fun)

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp stop_all_meetings do
    if SystemsRuntime.Proc.whereis(SalixMeet.MeetingSup) do
      SalixMeet.MeetingSup
      |> DynamicSupervisor.which_children()
      |> Enum.each(fn {_, pid, _, _} ->
        DynamicSupervisor.terminate_child(SalixMeet.MeetingSup, pid)
      end)
    end

    :ok
  end
end
