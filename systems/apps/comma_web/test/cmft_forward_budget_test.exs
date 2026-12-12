defmodule CommaWeb.CmftForwardBudgetTest do
  use SystemsClock.Case, async: false
  require SystemsRuntime.Proc
  import Ecto.Query

  alias CommaWeb.ChannelBridge
  alias SalixStore.Stations.Events

  # A bound workspace whose device lookup takes `lookup_ms` and whose
  # `cmft.dispatch` answers after `answer_ms`.
  defmodule Workspace do
    def set(lookup_ms, answer_ms),
      do: SystemsRuntime.PersistentTerm.put(__MODULE__, {lookup_ms, answer_ms})

    def get_device(_tenant, group, _device_id) do
      {lookup_ms, _answer_ms} = SystemsRuntime.PersistentTerm.get(__MODULE__)
      SystemsClock.sleep(lookup_ms)

      {:ok,
       %{
         "status" => "connected",
         "connector_run_id" => "run-1",
         "group_id" => group,
         "meta" => %{
           "device_kind" => "stillfail",
           "capabilities" => %{"cmft_v2" => 1, "session_scoped_mcp" => 1}
         }
       }}
    end

    def request(_run_id, "cmft.dispatch", params, _opts) do
      {_lookup_ms, answer_ms} = SystemsRuntime.PersistentTerm.get(__MODULE__)
      SystemsClock.sleep(answer_ms)
      {:ok, %{"ok" => true, "chat_key" => "chat-" <> params["id"]}}
    end
  end

  # The connector calls a process that is gone: an exit, not a result.
  defmodule GoneConnector do
    def request(_run_id, _method, _params, _opts),
      do: GenServer.call(:cmft_forward_budget_test_gone, :ping)
  end

  @project %{
    salix_tenant_id: "tenant",
    salix_group_id: "group",
    project_id: "prj-budget",
    cmft_workspace_device_id: "device-1"
  }
  @identity %{
    agent_id: "agt-budget",
    role: "worker",
    name: "Worker",
    cft_session_id: "ses1_0000000000000091021",
    thread_key: "cmft:worker:prj-budget"
  }

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)

    saved =
      for key <- [:cmft_device_registry, :cmft_connector],
          do: {key, SystemsRuntime.get_env(:comma_web, key)}

    SystemsRuntime.put_env(:comma_web, :cmft_device_registry, Workspace)
    SystemsRuntime.put_env(:comma_web, :cmft_connector, Workspace)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase(Workspace)

      for {key, value} <- saved do
        if value,
          do: SystemsRuntime.put_env(:comma_web, key, value),
          else: SystemsRuntime.delete_env(:comma_web, key)
      end

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)
  end

  defp now, do: SystemsClock.monotonic_time(:millisecond)

  defp frame(id), do: %{"id" => id, "thread_key" => nil, "metadata" => %{}}

  defp forward(id, opts \\ []),
    do:
      ChannelBridge.forward(
        @project,
        @identity,
        frame(id),
        Keyword.merge([dispatch_budget_ms: 3_500, online_station_ids: []], opts)
      )

  defp queued do
    Comma.Repo.all(from(j in Oban.Job, where: j.worker == "CommaWeb.CmftDispatchWorker"))
    |> Enum.map(&{&1.args["dedupe_id"], &1.args["first_error"]})
  end

  # A station that takes the frame at once and never acks.
  defp silent_station do
    id = "station-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    owner = SystemsRuntime.Proc.self()

    SystemsRuntime.Proc.spawn_link(fn ->
      Events.subscribe(Events.station_topic(id))
      SystemsRuntime.Proc.send(owner, {:subscribed, id})

      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, ref, from, _frame} ->
          SystemsRuntime.Proc.send(from, {:comma_station_channel_inbound_sent, ref})
      end
    end)

    SystemsRuntime.Proc.receive do
      {:subscribed, ^id} -> %{kind: :station, id: id}
    end
  end

  test "a forward that outlasts its budget queues the frame once, the target lookups included" do
    # Target lookup takes 110 ms and workspace dispatch would take 100 ms more;
    # together they exceed the 150 ms budget (the eligible target reuses its run_id).
    Workspace.set(110, 100)
    started = now()

    assert {:ok, %{"queued" => true}} = forward("frame-budget", dispatch_budget_ms: 150)
    assert now() - started < 1_000
    assert queued() == [{"frame-budget", "timeout"}]
  end

  test "an exit inside the forward queues the frame once and leaves the caller running" do
    Workspace.set(0, 0)
    SystemsRuntime.put_env(:comma_web, :cmft_connector, GoneConnector)

    assert {:ok, %{"queued" => true}} = forward("frame-gone")
    assert queued() == [{"frame-gone", "station_disconnected"}]
    assert Process.alive?(self())
  end

  test "a healthy workspace after a station that never acks takes the frame" do
    Workspace.set(0, 20)

    assert {:ok, %{"ok" => true}} =
             ChannelBridge.dispatch_first(
               [silent_station(), %{kind: :workspace, id: "device-1"}],
               @project,
               @identity,
               frame("frame-next"),
               ack_timeout_ms: 80
             )

    assert queued() == []
  end
end
