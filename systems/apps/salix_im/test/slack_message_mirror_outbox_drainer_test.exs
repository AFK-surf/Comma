defmodule SalixIM.SlackMessageMirrorOutboxDrainerTest do
  require SystemsRuntime.Proc

  @moduledoc """
  The outbox drainer against the real outbox table and a scripted writer.

  The property from `tla/salix/SlackMirrorOutbox.tla` that code has to keep:
  a row is deleted only after the write was acknowledged, and a failed write
  leaves every row of the batch in place.
  """
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:slack_mirror_outbox]

  alias SalixIM.SlackMessageMirror.OutboxDrainer
  alias SalixStore.{Repo, SlackMirrorOutbox}

  defmodule ScriptedWriter do
    @moduledoc false
    def write_batch(rows) do
      pid = SystemsRuntime.fetch_env!(:salix_im, :outbox_drainer_test_pid)
      SystemsRuntime.Proc.send(pid, {:write, SystemsRuntime.Proc.self(), rows})

      # Only a test that scripts an answer waits for one; every other write
      # acknowledges immediately.
      if SystemsRuntime.get_env(:salix_im, :outbox_drainer_test_scripted, false) do
        pid_ref = SystemsRuntime.Proc.monitor(pid)

        SystemsRuntime.Proc.receive do
          {:answer, answer} ->
            SystemsRuntime.Proc.demonitor(pid_ref, [:flush])
            answer

          {:DOWN, ^pid_ref, :process, ^pid, _} ->
            :ok
        end
      else
        :ok
      end
    end

    def write_reaction_batch(_rows), do: :ok
    def write_pin_batch(_rows), do: :ok
    def write_metadata_batch(_rows), do: :ok
    def write_event_triggers(_rows), do: :ok
  end

  defmodule DisabledWriter do
    @moduledoc false
    def enabled?, do: false
  end

  setup do
    SystemsRuntime.put_env(:salix_im, :outbox_drainer_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_im, :outbox_drainer_test_pid)
      SystemsRuntime.delete_env(:salix_im, :outbox_drainer_test_scripted)
    end)

    :ok
  end

  test "an acknowledged batch is deleted, oldest first" do
    for n <- 1..3, do: :ok = SlackMirrorOutbox.append(row(n))

    assert :idle = OutboxDrainer.drain_once(writer: ScriptedWriter, batch_size: 10)

    assert_received {:write, _from, rows}
    assert Enum.map(rows, & &1["text"]) == ["row 1", "row 2", "row 3"]
    assert pending() == 0
  end

  test "a failed batch stays, is counted, and comes back after its backoff" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    for n <- 1..2, do: :ok = SlackMirrorOutbox.append(row(n))

    handler = "outbox-batch-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :slack_mirror, :outbox, :batch],
      fn _event, measurements, metadata, _config ->
        SystemsRuntime.Proc.send(parent, {:batch, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    SystemsRuntime.put_env(:salix_im, :outbox_drainer_test_scripted, true)

    task =
      SystemsRuntime.Task.async(fn ->
        OutboxDrainer.drain_once(
          writer: ScriptedWriter,
          batch_size: 10,
          claim_ttl_ms: 60_000,
          drain_ms: 100
        )
      end)

    from =
      SystemsRuntime.Proc.receive do
        {:write, from, _rows} -> from
      end

    SystemsRuntime.Proc.send(from, {:answer, {:error, :clickhouse_down}})

    assert {:error, :clickhouse_down} = SystemsRuntime.Task.await(task, :infinity)
    SystemsRuntime.put_env(:salix_im, :outbox_drainer_test_scripted, false)
    assert_received {:batch, %{count: 2}, %{outcome: :failed}}
    assert pending() == 2

    assert %{rows: [[2]]} =
             Repo.query!("SELECT count(*) FROM slack_mirror_outbox WHERE attempts = 1")

    # Held back: attempts 0 -> backoff of one drain interval (100 ms), replacing
    # the 60 s claim lease.
    assert :idle =
             OutboxDrainer.drain_once(
               writer: ScriptedWriter,
               batch_size: 10,
               claim_ttl_ms: 60_000,
               drain_ms: 100
             )

    refute_received {:write, _from, _rows}

    SystemsClock.advance(99)

    assert :idle =
             OutboxDrainer.drain_once(
               writer: ScriptedWriter,
               batch_size: 10,
               claim_ttl_ms: 60_000,
               drain_ms: 100
             )

    refute_received {:write, _from, _rows}

    SystemsClock.advance(2)

    assert :idle =
             OutboxDrainer.drain_once(
               writer: ScriptedWriter,
               batch_size: 10,
               claim_ttl_ms: 60_000,
               drain_ms: 100
             )

    assert_received {:write, _from, rows}
    assert length(rows) == 2
    assert pending() == 0
  end

  test "drain_once notifies patrol for live webhook messages and skips backfill rows" do
    parent = SystemsRuntime.Proc.self()
    :ok = SlackMirrorOutbox.append(row(1))
    :ok = SlackMirrorOutbox.append(Map.put(row(2), "ingest_source", "backfill"))

    assert :idle =
             OutboxDrainer.drain_once(
               writer: ScriptedWriter,
               batch_size: 10,
               patrol_notifier: fn channels ->
                 SystemsRuntime.Proc.send(parent, {:patrol_notified, channels})
               end
             )

    assert_received {:patrol_notified, [{"ten1_drain", "C_DRAIN"}]}

    # A backfill-only batch must not wake Triage patrol.
    :ok = SlackMirrorOutbox.append(Map.put(row(3), "ingest_source", "backfill"))

    assert :idle =
             OutboxDrainer.drain_once(
               writer: ScriptedWriter,
               batch_size: 10,
               patrol_notifier: fn channels ->
                 SystemsRuntime.Proc.send(parent, {:patrol_notified, channels})
               end
             )

    refute_received {:patrol_notified, _}
  end

  test "notify wakes an idle drainer immediately without waiting for drain_ms" do
    sup = start_supervised!({SystemsRuntime.TaskSupervisor, name: nil})

    drainer =
      start_supervised!(
        {OutboxDrainer,
         name: nil,
         task_supervisor: sup,
         writer: ScriptedWriter,
         start_delay_ms: 60_000,
         drain_ms: 60_000,
         patrol_notifier: fn _ -> :ok end}
      )

    :ok = SlackMirrorOutbox.append(row(10))
    assert :ok = OutboxDrainer.notify(drainer)

    written =
      receive do
        {:write, _from, [row]} -> row
      end

    assert written["text"] == "row 10"
  end

  defp pending do
    %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM slack_mirror_outbox")
    count
  end

  defp row(n) do
    ts_us = 1_787_019_000_000_000 + n

    %{
      "event_date" => "2026-08-18",
      "tenant_id" => "ten1_drain",
      "workspace_id" => "T_DRAIN",
      "channel_id" => "C_DRAIN",
      "message_ts_us" => ts_us,
      "message_ts" => "1787019000.#{String.pad_leading(Integer.to_string(n), 6, "0")}",
      "version" => ts_us * 2,
      "deleted" => false,
      "text" => "row #{n}",
      "ingest_source" => "webhook"
    }
  end
end
