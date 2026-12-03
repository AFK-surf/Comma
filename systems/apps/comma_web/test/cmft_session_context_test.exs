defmodule CommaWeb.CmftSessionContextTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixAgent.InternalSessionStore

  # The CMFT inbound dispatcher of the test: the station acks at once.
  defmodule Dispatcher do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
  end

  @session "ses1_0000000000000091011"

  setup do
    previous_dispatcher = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    previous_line = SystemsRuntime.get_env(:salix_store, :seal_line_bytes)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Dispatcher)
    SystemsRuntime.put_env(:salix_store, :seal_line_bytes, 2_048)

    on_exit(fn ->
      restore(:salix_agent, :cmft_inbound_dispatcher, previous_dispatcher)
      restore(:salix_store, :seal_line_bytes, previous_line)
    end)

    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    %{agent_id: agent_id}
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp stage(agent_id, n) do
    source = "src_#{n}"

    SessionDelivery.stage(
      agent_id,
      %{
        source_message_id: source,
        payload: %{
          session_id: @session,
          kind: "user",
          role: "user",
          content: "input #{n} " <> String.duplicate("x", 200),
          trusted_origin: %{"provider" => "internal", "source_message_id" => source}
        }
      },
      cmft_check: true
    )
  end

  defp archive_all(agent_id) do
    case InternalSessionStore.archive_pending(agent_id, @session) do
      {:ok, :archived} -> archive_all(agent_id)
      {:ok, :nothing_to_archive} -> :ok
    end
  end

  # Archive segment reads and archive directory queries the block makes.
  defp reads(fun) do
    queries = :counters.new(1, [])
    handler = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, metadata, counter ->
        if String.contains?(metadata.query || "", "salix_session_archives"),
          do: :counters.add(counter, 1, 1)
      end,
      queries
    )

    SalixStore.S3.Fake.reset_read_log()

    try do
      result = fun.()
      {result, segment_gets(), :counters.get(queries, 1)}
    after
      :telemetry.detach(handler)
    end
  end

  defp segment_gets do
    Enum.count(SalixStore.S3.Fake.read_log(), fn
      {:get, key} -> String.contains?(key, "/segments/")
      _other -> false
    end)
  end

  test "an inbound bundle and an MCP call read the CMFT Session from its owner, not its archive",
       %{agent_id: agent_id} do
    for n <- 1..60 do
      assert {:ok, :committed, []} = stage(agent_id, n)
      if rem(n, 10) == 0, do: archive_all(agent_id)
    end

    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    assert length(InternalSessionStore.normalized_catalog(session)) >= 10

    # The owner holds the revision its last write returned.
    assert {:ok, :committed, []} = stage(agent_id, 61)

    {bundle, gets, queries} =
      reads(fn ->
        CommaWeb.CmftContextBundle.session_context(agent_id, %{
          session_id: @session,
          source_message_id: "src_62",
          trusted_origin: %{"provider" => "internal"}
        })
      end)

    assert {gets, queries} == {0, 0}
    assert bundle.session_id == @session
    assert "src_61" in bundle.source_message_ids and "src_62" in bundle.source_message_ids

    {mcp, gets, queries} =
      reads(fn ->
        CommaWeb.StationMcp.session_context(%{agent_id: agent_id, session_id: @session}, [
          "src_61"
        ])
      end)

    assert {gets, queries} == {0, 0}
    assert mcp.source_message_ids == ["src_61"]
    assert [%{"source_message_id" => "src_61"}] = mcp.trusted_origins
  end
end
