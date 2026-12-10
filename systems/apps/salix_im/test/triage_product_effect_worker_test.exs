defmodule SalixIM.Triage.ProductEffectWorkerTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixIM.Triage.{AuditSink, ProductEffectWorker}

  test "the local rehearsal captures reply intent with zero external writes" do
    claim = claim("reply", 1)
    parent = SystemsRuntime.Proc.self()

    claim_fun = fn "local-pod", opts ->
      SystemsRuntime.Proc.send(parent, {:claim_opts, opts})
      {:ok, [claim]}
    end

    settle_fun = fn ^claim, effect ->
      SystemsRuntime.Proc.send(parent, {:settled_effect, effect})
      {:ok, %{status: :settled, state: :applied, result: %{}}}
    end

    assert {:ok, %{claimed: 1, applied: 1}} =
             ProductEffectWorker.process_once(
               adapter: AuditSink,
               holder: "local-pod",
               claim_fun: claim_fun,
               settle_fun: settle_fun
             )

    assert_received {:claim_opts, [limit: 5, lease_ms: 30_000]}

    assert_received {:settled_effect,
                     %{
                       adapter: :audit_sink,
                       outcome: :applied,
                       external_writes: 0,
                       communication: %{
                         "kind" => "reply",
                         "status" => "captured",
                         "text" => "Please confirm the owner."
                       }
                     }}
  end

  test "a local-completion retry audits the provider write that already happened" do
    claim = claim("reply", 1)

    assert {:ok, %{claimed: 1, retried: 1}} =
             ProductEffectWorker.process_once(
               adapter: __MODULE__.CompletionFailingAdapter,
               holder: "pod-a",
               claim_fun: fn _holder, _opts -> {:ok, [claim]} end,
               settle_fun: fn ^claim, effect ->
                 SystemsRuntime.Proc.send(
                   SystemsRuntime.Proc.self(),
                   {:completion_retry_effect, effect}
                 )

                 {:ok, %{status: :settled, state: :pending}}
               end
             )

    assert_received {:completion_retry_effect,
                     %{outcome: :failed, retry: true, external_writes: 1}}
  end

  test "a retryable delegation failure cannot settle the obligation as applied" do
    claim =
      put_in(claim("silence", 1).payload["delegations"], [
        %{"task" => "Inspect the rollout", "source_refs" => ["slack://T/C/1/2"]}
      ])

    settle_fun = fn ^claim, effect ->
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:settled_delegation_effect, effect})
      {:ok, %{status: :settled, state: if(effect.retry, do: :pending, else: :failed)}}
    end

    assert {:ok, %{claimed: 1, retried: 1, applied: 0}} =
             ProductEffectWorker.process_once(
               adapter: AuditSink,
               delegation_effect: __MODULE__.RetryableDelegationEffect,
               holder: "pod-a",
               claim_fun: fn _holder, _opts -> {:ok, [claim]} end,
               settle_fun: settle_fun
             )

    assert_received {:settled_delegation_effect,
                     %{
                       outcome: :failed,
                       retry: true,
                       metadata: %{
                         "delegation_error" => "task_create_unavailable",
                         "delegations" => [%{"status" => "retry_scheduled"}]
                       }
                     }}
  end

  test "an effect waiting for the CMFT voice keeps retrying past the attempt limit" do
    claim = claim("reply", 5)
    test_pid = SystemsRuntime.Proc.self()

    run = fn adapter ->
      ProductEffectWorker.process_once(
        adapter: adapter,
        holder: "pod-a",
        claim_fun: fn _holder, _opts -> {:ok, [claim]} end,
        settle_fun: fn ^claim, effect ->
          SystemsRuntime.Proc.send(test_pid, {:settled, effect})
          {:ok, %{status: :settled, state: if(effect.retry, do: :pending, else: :failed)}}
        end
      )
    end

    assert {:ok, %{retried: 1}} = run.(__MODULE__.VoiceUnavailableAdapter)
    assert_received {:settled, %{outcome: :failed, retry: true, external_writes: 0}}

    # Any other retryable failure still stops at the limit.
    assert {:ok, %{failed: 1}} = run.(__MODULE__.FailingAdapter)
    assert_received {:settled, %{outcome: :failed, retry: false}}
  end

  test "notify wakes an idle worker immediately and drains a full batch without waiting interval_ms" do
    parent = SystemsRuntime.Proc.self()
    counter = :atomics.new(1, [])

    claim_fun = fn _holder, opts ->
      n = :atomics.add_get(counter, 1, 1)
      SystemsRuntime.Proc.send(parent, {:claim_call, n, opts})

      case n do
        1 -> {:ok, [claim("silence", 1), claim("silence", 1)]}
        2 -> {:ok, [claim("silence", 1)]}
        _ -> {:ok, []}
      end
    end

    settle_fun = fn _claim, _effect ->
      {:ok, %{status: :settled, state: :applied, result: %{}}}
    end

    worker =
      start_supervised!(
        {ProductEffectWorker,
         name: nil,
         adapter: AuditSink,
         holder: "wake-pod",
         batch_size: 2,
         initial_delay_ms: 60_000,
         interval_ms: 60_000,
         claim_fun: claim_fun,
         settle_fun: settle_fun}
      )

    started_at = SystemsClock.monotonic_time(:millisecond)
    assert :ok = ProductEffectWorker.notify(worker)
    settle_receive({:claim_call, 1, [limit: 2, lease_ms: 30_000, fresh_only: true]})

    # Full batch (2 == batch_size) triggers an immediate fresh-only follow-up pass without waiting 60s.
    settle_receive({:claim_call, 2, [limit: 2, lease_ms: 30_000, fresh_only: true]})
    assert SystemsClock.monotonic_time(:millisecond) - started_at < 1_000
    settle_refute_receive({:claim_call, 3, _})
  end

  test "wake passes only claim fresh obligations and do not starve or amplify periodic retries" do
    parent = SystemsRuntime.Proc.self()
    counter = :atomics.new(1, [])

    claim_fun = fn _holder, opts ->
      n = :atomics.add_get(counter, 1, 1)
      SystemsRuntime.Proc.send(parent, {:retry_claim_call, n, opts})

      if Keyword.get(opts, :fresh_only, false) do
        # Only fresh (attempts == 0) rows exist on the first wake; retried rows stay out of fresh_only.
        if n == 1, do: {:ok, [claim("reply", 1), claim("reply", 1)]}, else: {:ok, []}
      else
        {:ok, [claim("reply", 2)]}
      end
    end

    settle_fun = fn _claim, _effect ->
      {:ok, %{status: :settled, state: :pending, result: %{}}}
    end

    worker =
      start_supervised!(
        {ProductEffectWorker,
         name: nil,
         adapter: __MODULE__.VoiceUnavailableAdapter,
         holder: "retry-pod",
         batch_size: 2,
         initial_delay_ms: 60_000,
         interval_ms: 60_000,
         claim_fun: claim_fun,
         settle_fun: settle_fun}
      )

    started_at = SystemsClock.monotonic_time(:millisecond)
    assert :ok = ProductEffectWorker.notify(worker)
    settle_receive({:retry_claim_call, 1, [limit: 2, lease_ms: 30_000, fresh_only: true]})
    # Follow-up drain checks fresh_only once more and stops when empty.
    settle_receive({:retry_claim_call, 2, [limit: 2, lease_ms: 30_000, fresh_only: true]})
    assert SystemsClock.monotonic_time(:millisecond) - started_at < 1_000

    # Subsequent wakes during the 60s window only pass fresh_only: true and never postpone the 60s periodic tick.
    assert :ok = ProductEffectWorker.notify(worker)
    settle_receive({:retry_claim_call, 3, [limit: 2, lease_ms: 30_000, fresh_only: true]})

    settle_after(60_000)
    assert_received {:retry_claim_call, 4, [limit: 2, lease_ms: 30_000]}
  end

  test "periodic tick does not swallow a queued wake behind it when the periodic batch retries" do
    parent = SystemsRuntime.Proc.self()

    claim_fun = fn _holder, opts ->
      fresh_only? = Keyword.get(opts, :fresh_only, false)
      SystemsRuntime.Proc.send(parent, {:ordered_claim, fresh_only?, opts})

      if fresh_only? do
        {:ok, [claim("silence", 1)]}
      else
        {:ok, [claim("reply", 1), claim("reply", 1)]}
      end
    end

    settle_fun = fn claim, _effect ->
      state =
        if get_in(claim, [:payload, "communication", "kind"]) == "silence",
          do: :applied,
          else: :pending

      {:ok, %{status: :settled, state: state, result: %{}}}
    end

    worker =
      start_supervised!(
        {ProductEffectWorker,
         name: nil,
         adapter: __MODULE__.VoiceUnavailableAdapter,
         holder: "order-pod",
         batch_size: 2,
         initial_delay_ms: 60_000,
         interval_ms: 60_000,
         claim_fun: claim_fun,
         settle_fun: settle_fun}
      )

    # Queue [:tick, :wake] in exact order before the worker processes either.
    :sys.suspend(worker)
    SystemsRuntime.Proc.send(worker, :tick)
    SystemsRuntime.Proc.send(worker, :wake)
    :sys.resume(worker)

    started_at = SystemsClock.monotonic_time(:millisecond)
    settle_receive({:ordered_claim, false, [limit: 2, lease_ms: 30_000]})
    settle_receive({:ordered_claim, true, [limit: 2, lease_ms: 30_000, fresh_only: true]})
    assert SystemsClock.monotonic_time(:millisecond) - started_at < 1_000
  end

  defmodule VoiceUnavailableAdapter do
    @behaviour SalixIM.Triage.ProductEffectAdapter
    @impl true
    def apply(_claim, _opts), do: {:error, :cmft_voice_unavailable, true}
  end

  defmodule FailingAdapter do
    @behaviour SalixIM.Triage.ProductEffectAdapter
    @impl true
    def apply(_claim, _opts), do: {:error, :source_unavailable, true}
  end

  defmodule CompletionFailingAdapter do
    @behaviour SalixIM.Triage.ProductEffectAdapter
    @impl true
    def apply(_claim, _opts),
      do: {:error, :triage_subscription_unavailable, true, 1}
  end

  defmodule RetryableDelegationEffect do
    def apply(_claim, _opts),
      do:
        {:error, :task_create_unavailable, true, [%{"index" => 0, "status" => "retry_scheduled"}]}
  end

  defp claim(kind, attempt) do
    %{
      namespace_key: String.duplicate("a", 64),
      run_id: "run-1",
      obligation_id: "triage-product-" <> String.duplicate("b", 64),
      attempt: attempt,
      claim_token: "claim-1",
      holder: "local-pod",
      lease_until: SystemsClock.utc_now(),
      payload: %{
        "target" => %{"channel_id" => "C1", "thread_ts" => "100.000001"},
        "communication" => communication(kind),
        "delegations" => []
      }
    }
  end

  defp communication("reply") do
    %{
      "kind" => "reply",
      "text" => "Please confirm the owner.",
      "source_refs" => ["slack://T1/C1/100.000001"]
    }
  end

  defp communication("reaction") do
    %{
      "kind" => "reaction",
      "emoji" => "tada",
      "source_refs" => ["slack://T1/C1/100.000001"]
    }
  end

  defp communication("silence"),
    do: %{"kind" => "silence", "reason" => "already_answered", "source_refs" => []}
end
