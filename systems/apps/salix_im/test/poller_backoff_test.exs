defmodule SalixIM.PollerBackoffTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  alias SalixIM.FeishuMessageMirror.OutboxDrainer, as: FeishuOutboxDrainer
  alias SalixIM.GroupTriage.Worker, as: TriageWorker
  alias SalixIM.LarkMessageRecord.OutboxDrainer, as: LarkOutboxDrainer
  alias SalixIM.PollerBackoff
  alias SalixIM.QQMessageRecord.OutboxDrainer, as: QQOutboxDrainer
  alias SalixIM.SlackMessageMirror.OutboxDrainer, as: SlackOutboxDrainer

  @moduletag :capture_log

  defmodule FakeOutbox do
    @moduledoc false

    def claim(_limit, _ttl_ms) do
      pid = SystemsRuntime.fetch_env!(:salix_im, :poller_backoff_test_pid)
      SystemsRuntime.Proc.send(pid, :claim)
      SystemsRuntime.get_env(:salix_im, :poller_backoff_claim_result, {:ok, []})
    end

    def claim_source_writes(_limit, _ttl_ms), do: {:ok, []}

    def oldest_pending_age_ms do
      pid = SystemsRuntime.fetch_env!(:salix_im, :poller_backoff_test_pid)
      SystemsRuntime.Proc.send(pid, :oldest_pending_age_ms)
      {:ok, 0}
    end
  end

  defmodule NoopWriter do
    @moduledoc false
    def enabled?, do: true
    def write_batch(_rows), do: :ok
    def write_messages(_rows), do: :ok
    def write_reaction_batch(_rows), do: :ok
    def write_pin_batch(_rows), do: :ok
    def write_metadata_batch(_rows), do: :ok
    def write_event_triggers(_rows), do: :ok
  end

  defmodule FailingStoreA do
    @moduledoc false

    def claim_due_batches(_holder, _limit, _opts) do
      pid = SystemsRuntime.fetch_env!(:salix_im, :poller_backoff_test_pid)
      SystemsRuntime.Proc.send(pid, {:store_a, :claim})

      case SystemsRuntime.get_env(:salix_im, :triage_store_a_claim, {:ok, []}) do
        {:raise, exception} -> raise exception
        result -> result
      end
    end

    def take_investigations(_limit, _opts) do
      pid = SystemsRuntime.fetch_env!(:salix_im, :poller_backoff_test_pid)
      SystemsRuntime.Proc.send(pid, {:store_a, :investigations})

      case SystemsRuntime.get_env(:salix_im, :triage_store_a_investigations, {:ok, []}) do
        {:raise, exception} -> raise exception
        result -> result
      end
    end
  end

  defmodule FailingStoreB do
    @moduledoc false

    def claim_due_batches(_holder, _limit, _opts) do
      pid = SystemsRuntime.fetch_env!(:salix_im, :poller_backoff_test_pid)
      SystemsRuntime.Proc.send(pid, {:store_b, :claim})
      {:ok, []}
    end

    def take_investigations(_limit, _opts) do
      pid = SystemsRuntime.fetch_env!(:salix_im, :poller_backoff_test_pid)
      SystemsRuntime.Proc.send(pid, {:store_b, :investigations})
      {:ok, []}
    end
  end

  setup do
    SystemsRuntime.put_env(:salix_im, :poller_backoff_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_im, :poller_backoff_test_pid)
      SystemsRuntime.delete_env(:salix_im, :poller_backoff_claim_result)
      SystemsRuntime.delete_env(:salix_im, :triage_store_a_claim)
      SystemsRuntime.delete_env(:salix_im, :triage_store_a_investigations)
    end)

    :ok
  end

  describe "PollerBackoff.delay_ms/3" do
    test "grows exponentially with equal jitter and respects max cap" do
      for _ <- 1..20 do
        assert PollerBackoff.delay_ms(1, 2_000, 60_000) in 2_000..4_000
        assert PollerBackoff.delay_ms(2, 2_000, 60_000) in 4_000..8_000
        assert PollerBackoff.delay_ms(3, 2_000, 60_000) in 8_000..16_000
        assert PollerBackoff.delay_ms(6, 2_000, 60_000) in 30_000..60_000
        assert PollerBackoff.delay_ms(20, 2_000, 60_000) in 30_000..60_000
      end
    end
  end

  describe "SlackMessageMirror.OutboxDrainer" do
    test "throttles lag reporting on idle ticks and backs off exponentially on claim error" do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)

      sup = start_supervised!({SystemsRuntime.TaskSupervisor, name: nil})

      {:ok, state} =
        SlackOutboxDrainer.init(
          name: nil,
          task_supervisor: sup,
          outbox: FakeOutbox,
          writer: NoopWriter,
          drain_ms: 2_000,
          lag_report_ms: 30_000,
          error_backoff_base_ms: 2_000,
          error_backoff_max_ms: 60_000
        )

      # Tick 1 (idle): runs claim + oldest_pending_age_ms (first lag report).
      {:noreply, state} = SlackOutboxDrainer.handle_info(:tick, state)
      result = SystemsRuntime.Task.await(state.task, :infinity)
      {:noreply, state} = SlackOutboxDrainer.handle_info({state.task.ref, result}, state)

      assert_received :claim
      assert_received :oldest_pending_age_ms
      assert state.consecutive_errors == 0

      # Tick 2 after 2s (idle): skips oldest_pending_age_ms because < 30s elapsed.
      SystemsClock.advance(2_000)
      {:noreply, state} = SlackOutboxDrainer.handle_info(:tick, state)
      result = SystemsRuntime.Task.await(state.task, :infinity)
      {:noreply, state} = SlackOutboxDrainer.handle_info({state.task.ref, result}, state)

      assert_received :claim
      refute_received :oldest_pending_age_ms

      # Tick 3 after 30s with DB error: skips lag report, increments consecutive_errors,
      # and :wake does not bypass the backoff timer.
      SystemsClock.advance(30_000)
      SystemsRuntime.put_env(:salix_im, :poller_backoff_claim_result, {:error, :queue_timeout})

      {:noreply, state} = SlackOutboxDrainer.handle_info(:tick, state)
      result = SystemsRuntime.Task.await(state.task, :infinity)
      {:noreply, state} = SlackOutboxDrainer.handle_info({state.task.ref, result}, state)

      assert_received :claim
      refute_received :oldest_pending_age_ms
      assert state.consecutive_errors == 1

      {:noreply, state_after_wake} = SlackOutboxDrainer.handle_info(:wake, state)
      assert is_nil(state_after_wake.task)
      assert state_after_wake.wake_pending == true

      # Recovery resets consecutive_errors to 0 and immediately reports lag
      # because the failing tick did not consume the 30s lag window.
      SystemsRuntime.put_env(:salix_im, :poller_backoff_claim_result, {:ok, []})
      {:noreply, state} = SlackOutboxDrainer.handle_info(:tick, state_after_wake)
      result = SystemsRuntime.Task.await(state.task, :infinity)
      {:noreply, state} = SlackOutboxDrainer.handle_info({state.task.ref, result}, state)

      assert_received :claim
      assert_received :oldest_pending_age_ms
      assert state.consecutive_errors == 0
    end
  end

  describe "Feishu, Lark, and QQ OutboxDrainers" do
    for {label, mod} <- [
          {"Feishu", FeishuOutboxDrainer},
          {"Lark", LarkOutboxDrainer},
          {"QQ", QQOutboxDrainer}
        ] do
      test "#{label} outbox drainer throttles lag query and backs off on claim errors" do
        SystemsClock.manual()
        on_exit(&SystemsClock.reset/0)

        sup = start_supervised!({SystemsRuntime.TaskSupervisor, name: nil})

        {:ok, state} =
          unquote(mod).init(
            name: nil,
            task_supervisor: sup,
            outbox: FakeOutbox,
            writer: NoopWriter,
            drain_ms: 2_000,
            lag_report_ms: 30_000
          )

        {:noreply, state} = unquote(mod).handle_info(:tick, state)
        result = SystemsRuntime.Task.await(state.task, :infinity)
        {:noreply, state} = unquote(mod).handle_info({state.task.ref, result}, state)

        assert_received :claim
        assert_received :oldest_pending_age_ms
        assert state.consecutive_errors == 0

        SystemsClock.advance(2_000)
        {:noreply, state} = unquote(mod).handle_info(:tick, state)
        result = SystemsRuntime.Task.await(state.task, :infinity)
        {:noreply, state} = unquote(mod).handle_info({state.task.ref, result}, state)

        assert_received :claim
        refute_received :oldest_pending_age_ms

        SystemsClock.advance(30_000)
        SystemsRuntime.put_env(:salix_im, :poller_backoff_claim_result, {:error, :queue_timeout})
        {:noreply, state} = unquote(mod).handle_info(:tick, state)
        result = SystemsRuntime.Task.await(state.task, :infinity)
        {:noreply, state} = unquote(mod).handle_info({state.task.ref, result}, state)

        assert_received :claim
        refute_received :oldest_pending_age_ms
        assert state.consecutive_errors == 1

        # Recovery immediately reports lag without waiting another 30s window.
        SystemsRuntime.put_env(:salix_im, :poller_backoff_claim_result, {:ok, []})
        {:noreply, state} = unquote(mod).handle_info(:tick, state)
        result = SystemsRuntime.Task.await(state.task, :infinity)
        {:noreply, state} = unquote(mod).handle_info({state.task.ref, result}, state)

        assert_received :claim
        assert_received :oldest_pending_age_ms
        assert state.consecutive_errors == 0
      end
    end
  end

  describe "GroupTriage.Worker" do
    test "throttles investigation sweeps, short-circuits on DB error, and backs off" do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)

      {:ok, state} =
        TriageWorker.init(
          interval_ms: 2_000,
          investigation_interval_ms: 15_000,
          max_backoff_ms: 60_000,
          stores: [FailingStoreA, FailingStoreB]
        )

      # Tick 1: checks both claim and investigations on both stores.
      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      assert_received {:store_a, :investigations}
      assert_received {:store_b, :claim}
      assert_received {:store_b, :investigations}
      assert state.consecutive_errors == 0

      # Tick 2 after 2s: skips investigations (< 15s elapsed).
      SystemsClock.advance(2_000)
      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      assert_received {:store_b, :claim}
      refute_received {:store_a, :investigations}
      refute_received {:store_b, :investigations}
      assert state.consecutive_errors == 0

      # Tick 3 with DB error on store A: short-circuits store B and increments backoff.
      SystemsClock.advance(15_000)
      SystemsRuntime.put_env(:salix_im, :triage_store_a_claim, {:error, :queue_timeout})

      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      refute_received {:store_a, :investigations}
      refute_received {:store_b, :claim}
      assert state.consecutive_errors == 1

      # Recovery on Tick 4 resets consecutive_errors and runs due investigations immediately.
      SystemsRuntime.put_env(:salix_im, :triage_store_a_claim, {:ok, []})
      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      assert_received {:store_a, :investigations}
      assert_received {:store_b, :claim}
      assert_received {:store_b, :investigations}
      assert state.consecutive_errors == 0
    end

    test "rescues DBConnection.ConnectionError on claim_due_batches and take_investigations without crashing" do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)

      queue_timeout = %DBConnection.ConnectionError{
        message: "queue_timeout",
        reason: :queue_timeout
      }

      {:ok, state} =
        TriageWorker.init(
          interval_ms: 2_000,
          investigation_interval_ms: 15_000,
          max_backoff_ms: 60_000,
          stores: [FailingStoreA, FailingStoreB]
        )

      # Case 1: claim_due_batches raises DBConnection.ConnectionError -> no crash,
      # short-circuits store B, increments consecutive_errors, preserves investigation due state.
      SystemsRuntime.put_env(:salix_im, :triage_store_a_claim, {:raise, queue_timeout})
      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      refute_received {:store_a, :investigations}
      refute_received {:store_b, :claim}
      assert state.consecutive_errors == 1
      assert is_nil(state.last_investigations_at_ms)

      # Recovery resets consecutive_errors to 0 and runs investigations immediately.
      SystemsRuntime.put_env(:salix_im, :triage_store_a_claim, {:ok, []})
      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      assert_received {:store_a, :investigations}
      assert_received {:store_b, :claim}
      assert_received {:store_b, :investigations}
      assert state.consecutive_errors == 0
      recorded_at = state.last_investigations_at_ms
      refute is_nil(recorded_at)

      # Case 2: take_investigations raises DBConnection.ConnectionError -> no crash,
      # short-circuits store B, preserves last_investigations_at_ms, increments consecutive_errors.
      SystemsClock.advance(15_000)
      SystemsRuntime.put_env(:salix_im, :triage_store_a_investigations, {:raise, queue_timeout})
      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      assert_received {:store_a, :investigations}
      refute_received {:store_b, :claim}
      assert state.consecutive_errors == 1
      assert state.last_investigations_at_ms == recorded_at

      # Recovery resets consecutive_errors to 0 and retries due investigations immediately.
      SystemsRuntime.put_env(:salix_im, :triage_store_a_investigations, {:ok, []})
      {:noreply, state} = TriageWorker.handle_info(:tick, state)

      assert_received {:store_a, :claim}
      assert_received {:store_a, :investigations}
      assert_received {:store_b, :claim}
      assert_received {:store_b, :investigations}
      assert state.consecutive_errors == 0
      assert state.last_investigations_at_ms > recorded_at
    end
  end
end
