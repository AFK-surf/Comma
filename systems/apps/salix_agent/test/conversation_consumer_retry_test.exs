defmodule SalixAgent.ConversationConsumerRetryTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{AgentRoleActor, ConversationConsumer}

  @source %{group_id: "grp1_a", conversation_id: "cnv1_a", participant_id: "ptp1_a"}

  # A switch in progress parks consumption, so an accepted hint is only queued
  # and no task starts: `source_pending` shows which hints were accepted.
  defp ended(data, result) do
    ConversationConsumer.finish(%{data | source_ref: @source, source_result: result})
  end

  defp unready(data),
    do: ended(data, {:error, {:source_unready, :local_file_device_disconnected}})

  test "an unready source ignores other hints and is asked again on one backing-off timer" do
    data = unready(%AgentRoleActor{agent_id: "agt1_a", switch_pending: true})

    # Recovery hints every unfinished source each second; a held one ignores them.
    data = ConversationConsumer.notify(data, @source)

    data =
      ConversationConsumer.notify(data, @source, {nil, SystemsClock.monotonic_time(:millisecond)})

    assert data.source_pending == []

    SystemsClock.advance(4_900)
    settle_refute_receive({:retry_conversation_source, _, _}, 10)
    SystemsClock.advance(100)
    settle_receive({:retry_conversation_source, @source, ref})

    # A stale or foreign timer is ignored.
    assert ConversationConsumer.retry_due(data, @source, SystemsRuntime.Proc.make_ref()) == data

    data = ConversationConsumer.retry_due(data, @source, ref)
    assert data.source_pending == [@source]

    data = unready(%{data | source_pending: []})
    SystemsClock.advance(9_900)
    settle_refute_receive({:retry_conversation_source, _, _}, 10)
    SystemsClock.advance(100)
    settle_receive({:retry_conversation_source, @source, ref})
    data = ConversationConsumer.retry_due(data, @source, ref)

    # The wait stops growing at fifteen seconds.
    data =
      Enum.reduce(1..3, data, fn _, data ->
        data = unready(%{data | source_pending: []})
        SystemsClock.advance(15_000)
        settle_receive({:retry_conversation_source, @source, ref})
        ConversationConsumer.retry_due(data, @source, ref)
      end)

    assert data.source_retry[@source].delay == 15_000

    # Delivery ends the hold: hints are taken again and the wait starts over.
    data = ended(%{data | source_pending: []}, {:done, %{}})
    refute Map.has_key?(data.source_retry, @source)
    assert ConversationConsumer.notify(data, @source).source_pending == [@source]
    _ = unready(%{data | source_pending: []})
    SystemsClock.advance(5_000)
    settle_receive({:retry_conversation_source, @source, _})
  end

  test "other failures keep the five-second retry and do not hold the source" do
    data = ended(%AgentRoleActor{agent_id: "agt1_a", switch_pending: true}, {:error, :timeout})
    assert ConversationConsumer.notify(data, @source).source_pending == [@source]
    SystemsClock.advance(5_000)
    settle_receive({:retry_conversation_source, @source})
  end

  test "a hint that arrived while the unready read ran does not read it again at once" do
    other = %{@source | conversation_id: "cnv1_b"}

    data =
      unready(%AgentRoleActor{
        agent_id: "agt1_a",
        switch_pending: true,
        source_pending: [@source, other]
      })

    assert data.source_pending == [other]
    SystemsClock.advance(5_000)
    settle_receive({:retry_conversation_source, @source, _})
  end
end
