defmodule SalixAgent.SessionDeliveryCmftTimingTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle
  require SystemsRuntime.Proc

  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixAgent.DeliveryTelemetry

  defmodule LogCapture do
    def log(%{meta: %{diagnostic: event}}, %{config: %{owner: owner}}),
      do: SystemsRuntime.Proc.send(owner, {:diagnostic, event})

    def log(_, _), do: :ok
  end

  # The CMFT inbound dispatcher of the test: the station acks after the time
  # the test sets, or answers the error it sets.
  defmodule Dispatcher do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts) do
      {:cmft_forward,
       fn ->
         {wait_ms, answer} = SystemsRuntime.PersistentTerm.get({__MODULE__, :station})
         SystemsClock.sleep(wait_ms)
         answer
       end}
    end
  end

  setup do
    SystemsRuntime.ETS.delete_all_objects(DeliveryTelemetry.Buffer)
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Dispatcher)

    :ok =
      :logger.add_handler(:cmft_timing_test, LogCapture, %{
        config: %{owner: SystemsRuntime.Proc.self()}
      })

    on_exit(fn ->
      :logger.remove_handler(:cmft_timing_test)
      SystemsRuntime.PersistentTerm.erase({Dispatcher, :station})

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)
    end)

    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    %{worker: start_supervised!(DeliveryTelemetry), agent_id: agent_id}
  end

  # The input's Session row and dedupe row are written before the frame
  # leaves, so the agent exists.
  defp stage(agent_id, source) do
    entry = %{
      source_message_id: source,
      payload: %{
        session_id: SalixStore.Ids.new_session_id(),
        role: "user",
        content: "private message text",
        source_sent_at_ms: 1_700_000_000_000
      }
    }

    SessionDelivery.stage(agent_id, entry, cmft_check: true)
  end

  defp logged(worker, phase) do
    SystemsRuntime.Proc.send(worker, :flush)
    settle_receive({:diagnostic, %{phase: ^phase} = event})
    event
  end

  test "a CMFT delivery logs how long the station took to ack it", %{
    worker: worker,
    agent_id: agent_id
  } do
    SystemsRuntime.PersistentTerm.put({Dispatcher, :station}, {3_000, {:ok, %{ack: true}}})
    stage(agent_id, "im_provider:slack:connect:Ev-slow")

    forward = logged(worker, "cmft_forward")
    assert forward.outcome == "ok"
    assert forward.duration_ms == 3_000
    assert forward.source_key == DeliveryTelemetry.source_key("im_provider:slack:connect:Ev-slow")
    assert forward.source_sent_at_ms == 1_700_000_000_000
    assert logged(worker, "cmft_prepare").outcome == "ok"
    assert %{phase: "cmft_commit"} = logged(worker, "cmft_commit")
    refute inspect(forward) =~ "private message text"
  end

  test "a station refusal is logged with its class and no message data", %{
    worker: worker,
    agent_id: agent_id
  } do
    refused = {:error, {:cmft_inbound_rejected, %{"text" => "private message text"}}}
    SystemsRuntime.PersistentTerm.put({Dispatcher, :station}, {10, refused})
    assert ^refused = stage(agent_id, "im_provider:slack:connect:Ev-refused")

    forward = logged(worker, "cmft_forward")
    assert forward.outcome == "error"
    assert forward.reason == "other"
    assert forward.error_class == "cmft_inbound_rejected"
    refute inspect(forward) =~ "private message text"
  end

  test "a station timeout is logged by its class and commits nothing", %{
    worker: worker,
    agent_id: agent_id
  } do
    SystemsRuntime.PersistentTerm.put({Dispatcher, :station}, {2_500, {:error, :timeout}})
    assert {:error, :timeout} = stage(agent_id, "im_provider:slack:connect:Ev-timeout")

    forward = logged(worker, "cmft_forward")
    assert forward.outcome == "error"
    assert forward.reason == "timeout"
    assert forward.duration_ms == 2_500
    assert forward.error_class == "timeout"
    settle_refute_receive({:diagnostic, %{phase: "cmft_commit"}})
  end
end
