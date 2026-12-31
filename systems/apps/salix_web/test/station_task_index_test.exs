defmodule SalixWeb.StationTaskIndexTest do
  @moduledoc """
  `task.index` on a Connector run (`SalixWeb.StationTaskIndex`): a station
  that proved its key with `relay_register` sends its Task index while it is
  an active station of the run's Group, and the Device records the station
  it runs. Any other run is answered `not_this_group`; a connection over its
  page rate is answered `rate_limited`.
  """
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  import Ecto.Query

  alias SalixEnv.ConnectorTokens
  alias SalixStore.{Repo, Stations}
  alias SalixStore.StationTaskIndex.Row
  alias SalixWeb.StationTaskIndex

  @prefix "comma-salix-relay-v1:"

  defmodule Client do
    @moduledoc "A station's Connector: it reports `connected` and every answer to the test."
    use WebSockex

    def start(token, test_pid) do
      ws = String.replace(SalixWeb.Application.base_url(), "http://", "ws://")
      query = URI.encode_query(%{"name" => "station-mac", "os" => "darwin"})

      WebSockex.start(ws <> "/v1/connect?" <> query, __MODULE__, test_pid,
        extra_headers: [{"authorization", "Bearer " <> token}]
      )
    end

    @impl true
    def handle_frame({:text, raw}, test_pid) do
      case Jason.decode!(raw) do
        %{"type" => "connected"} = connected ->
          SystemsRuntime.Proc.send(test_pid, {:connected, connected})
          {:ok, test_pid}

        %{"type" => "heartbeat"} ->
          {:reply, {:text, Jason.encode!(%{"type" => "heartbeat"})}, test_pid}

        %{"type" => type, "id" => id} = answer when type in ["response", "error"] ->
          SystemsRuntime.Proc.send(test_pid, {:answer, id, answer})
          {:ok, test_pid}

        _ ->
          {:ok, test_pid}
      end
    end

    @impl true
    def handle_info({:send, frame}, test_pid),
      do: {:reply, {:text, Jason.encode!(frame)}, test_pid}
  end

  setup do
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Station Task index"})
    tenant_id = tenant["tenant_id"]
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Index WS"}, tenant_id)
    {:ok, other} = Salix.Control.Groups.create(%{"name" => "Other WS"}, tenant_id)
    {:ok, tenant_id: tenant_id, group_id: group["group_id"], other_group_id: other["group_id"]}
  end

  defp connect(tenant_id, group_id) do
    {:ok, credential} = ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{})
    {:ok, pid} = Client.start(credential["token"], SystemsRuntime.Proc.self())

    on_exit(fn ->
      if SystemsRuntime.Proc.alive?(pid), do: SystemsRuntime.Proc.exit(pid, :kill)
    end)

    settle_receive({:connected, connected})
    %{pid: pid, connected: connected, device_id: credential["device_id"]}
  end

  defp request(%{pid: pid}, id, method, params) do
    SystemsRuntime.Proc.send(
      pid,
      {:send, %{"type" => "request", "id" => id, "method" => method, "params" => params}}
    )

    settle_receive({:answer, ^id, answer})
    answer
  end

  # The station proves its key: the iroh endpoint id is the station id.
  defp register(conn, {public, private}) do
    run = conn.connected["connector_run_id"]
    challenge = conn.connected["relay_challenge"]
    message = @prefix <> run <> ":" <> challenge

    params = %{
      "endpoint_id" => Base.encode16(public, case: :lower),
      "signature" =>
        Base.encode64(SystemsRuntime.Proc.sign(:eddsa, :none, message, [private, :ed25519]))
    }

    assert %{"type" => "response"} = request(conn, "register", "relay_register", params)
  end

  defp station_key do
    {public, private} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    {public, private, Base.encode16(public, case: :lower)}
  end

  defp reset_page(rows) do
    %{"epoch" => "e1", "reset" => true, "through" => length(rows), "rows" => rows}
  end

  defp row(thread, rev) do
    %{
      "thread" => thread,
      "rev" => rev,
      "title" => "Fix the build",
      "status" => "in_progress",
      "created_at" => 1_000,
      "last_activity_at" => 2_000
    }
  end

  test "a station that proved its key sends its Task index, and its Device records the station",
       %{tenant_id: tenant_id, group_id: group_id} do
    {public, private, station_id} = station_key()
    {:ok, _station, nil} = Stations.admit(tenant_id, group_id, station_id)
    conn = connect(tenant_id, group_id)
    register(conn, {public, private})
    :ok = StationTaskIndex.subscribe(group_id, SystemsRuntime.Proc.self())

    assert %{"type" => "response", "result" => %{"epoch" => "e1", "through" => 1}} =
             request(conn, "index-1", "task.index", reset_page([row("EMBER/1", 1)]))

    # A change Salix applied is told to the Group's subscribers; a page that
    # changes nothing is not.
    assert_received {:station_tasks_invalidated, ^group_id}

    assert %{"type" => "response", "result" => %{"through" => 1}} =
             request(conn, "index-2", "task.index", %{
               "epoch" => "e1",
               "since" => 1,
               "through" => 1,
               "rows" => []
             })

    refute_received {:station_tasks_invalidated, _}
    assert [%{thread: "EMBER/1", station_id: ^station_id}] = StationTaskIndex.list(group_id)

    assert [%Row{group_id: ^group_id, device_id: device_id, thread: "EMBER/1"}] =
             Repo.all(from(r in Row, where: r.station_id == ^station_id))

    assert device_id == conn.device_id

    assert settle_until(fn ->
             match?(
               {:ok, %{"station_id" => ^station_id}},
               SalixEnv.Control.get_environment(conn.device_id, group_id, tenant_id)
             )
           end)
  end

  test "a run that proved no station, or a station of another Group, is answered not_this_group",
       %{tenant_id: tenant_id, group_id: group_id, other_group_id: other_group_id} do
    {public, private, station_id} = station_key()
    {:ok, _station, nil} = Stations.admit(tenant_id, other_group_id, station_id)
    conn = connect(tenant_id, group_id)
    page = reset_page([row("EMBER/1", 1)])

    assert %{"type" => "error", "error" => "not_this_group"} =
             request(conn, "before", "task.index", page)

    register(conn, {public, private})

    assert %{"type" => "error", "error" => "not_this_group"} =
             request(conn, "elsewhere", "task.index", page)

    # Moved into the run's Group, then removed from it.
    {:ok, _station, _moved} = Stations.admit(tenant_id, group_id, station_id)
    assert %{"type" => "response"} = request(conn, "here", "task.index", page)
    :ok = Stations.remove(tenant_id, group_id, station_id)

    assert %{"type" => "error", "error" => "not_this_group"} =
             request(conn, "removed", "task.index", page)

    assert Repo.all(from(r in Row, where: r.station_id == ^station_id)) == []
  end

  test "a connection sends at most 4 pages a second" do
    {:ok, window} = StationTaskIndex.admit(nil, 0)
    {:ok, window} = StationTaskIndex.admit(window, 10)
    {:ok, window} = StationTaskIndex.admit(window, 20)
    {:ok, window} = StationTaskIndex.admit(window, 30)
    assert {:error, :rate_limited} = StationTaskIndex.admit(window, 999)
    assert {:ok, %{count: 1}} = StationTaskIndex.admit(window, 1_000)
  end

  test "an asynchronous page from a replaced physical run cannot overwrite the index",
       %{tenant_id: tenant, group_id: group} do
    {public, private, station} = station_key()
    {:ok, _station, nil} = Stations.admit(tenant, group, station)
    conn = connect(tenant, group)
    register(conn, {public, private})

    assert %{"type" => "response"} =
             request(conn, "current", "task.index", reset_page([row("EMBER/1", 1)]))

    {:ok, device} = SalixEnv.Registry.get_device(tenant, group, conn.device_id)
    context = SalixStore.ComputeStation.connection(tenant, group, device)

    {:ok, _, _replacement} =
      SalixEnv.Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => tenant,
          "group_id" => group,
          "device_id" => conn.device_id,
          "connector_id" => device["connector_id"]
        },
        transport_id: "index-replacement-" <> SystemsRuntime.Proc.uuid()
      )

    assert {:error, _} =
             StationTaskIndex.receive_page(station, context, reset_page([row("EMBER/1", 2)]))

    assert [%Row{rev: 1}] = Repo.all(from(r in Row, where: r.station_id == ^station))
  end

  test "a managed page uses its proved generation instead of the Device's newer Workload",
       %{tenant_id: tenant, group_id: group} do
    {_public, _private, station} = station_key()
    {:ok, _station, nil} = Stations.admit(tenant, group, station)
    conversation = "index-" <> SystemsRuntime.Proc.uuid()

    {:ok, workload} =
      SalixStore.CodingSandboxes.create(%{
        tenant_id: tenant,
        group_id: group,
        conversation_id: conversation,
        workspace: "comma:" <> group,
        repo: %{"owner" => "acme", "name" => "api"}
      })

    {:ok, _, device} =
      SalixEnv.Registry.connect(to_string(node()), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "device_id" => workload.spec["device_id"],
        "connector_id" => workload.spec["connector_id"],
        "workload_id" => workload.id,
        "workload_generation" => workload.generation,
        "managed_compute" => true
      })

    context = SalixStore.ComputeStation.connection(tenant, group, device)

    assert {:ok, _held} =
             StationTaskIndex.receive_page(station, context, reset_page([row("EMBER/1", 1)]))

    assert {:ok, _stopped} =
             SalixStore.CodingSandboxes.update(workload.id, fn current ->
               {:ok, Map.put(current.spec, "state", "stopped")}
             end)

    assert {:ok, _next} = SalixStore.CodingSandboxes.advance(workload.id)

    assert {:error, _} =
             StationTaskIndex.receive_page(station, context, reset_page([row("EMBER/1", 2)]))

    assert [%Row{rev: 1}] = Repo.all(from(r in Row, where: r.station_id == ^station))
  end

  test "subscribe_all/1 receives {:station_tasks_invalidated, group_id} when any group's index changes",
       %{tenant_id: tenant, group_id: group} do
    {public, private, station} = station_key()
    {:ok, _station, nil} = Stations.admit(tenant, group, station)
    conn = connect(tenant, group)
    register(conn, {public, private})

    assert :ok = StationTaskIndex.subscribe_all(SystemsRuntime.Proc.self())

    assert %{"type" => "response"} =
             request(conn, "all-sub", "task.index", reset_page([row("EMBER/9", 1)]))

    assert_received {:station_tasks_invalidated, ^group}
  end

  test "a still.fail station page notifies subscribe_all/1 without waking group member subscribers",
       %{tenant_id: tenant, group_id: group} do
    {:ok, "comma " <> rest} = SalixEnv.StillfailDevices.connect_line(group, tenant)
    [_server, token] = String.split(rest, " ")
    {:ok, pid} = Client.start(token, SystemsRuntime.Proc.self())

    on_exit(fn ->
      if SystemsRuntime.Proc.alive?(pid), do: SystemsRuntime.Proc.exit(pid, :kill)
    end)

    settle_receive({:connected, connected})
    conn = %{pid: pid, connected: connected, device_id: connected["device_id"]}

    :ok = StationTaskIndex.subscribe(group, SystemsRuntime.Proc.self())

    assert %{"type" => "response", "result" => %{"epoch" => "e1", "through" => 1}} =
             request(conn, "sf-1", "task.index", reset_page([row("CHAT/1", 1)]))

    refute_received {:station_tasks_invalidated, ^group}
    assert StationTaskIndex.list(group) == []

    # Global subscribers (`subscribe_all/1`) still receive still.fail updates.
    :ok = StationTaskIndex.subscribe_all(SystemsRuntime.Proc.self())

    assert %{"type" => "response", "result" => %{"epoch" => "e1", "through" => 2}} =
             request(conn, "sf-2", "task.index", %{
               "epoch" => "e1",
               "since" => 1,
               "through" => 2,
               "rows" => [row("CHAT/2", 2)]
             })

    assert_received {:station_tasks_invalidated, ^group}
    assert StationTaskIndex.list(group) == []
  end

  test "an owned desktop computer syncs its Task index without enrollment and stays visible only to its owner",
       %{tenant_id: tenant, group_id: group, other_group_id: other} do
    {public, private, station} = station_key()

    connect_owned = fn target_group ->
      {:ok, credential} =
        ConnectorTokens.create_group_connector_token(target_group, tenant, %{
          "meta" => %{"owner_user_id" => "usr_owner_lin"}
        })

      {:ok, pid} = Client.start(credential["token"], SystemsRuntime.Proc.self())

      on_exit(fn ->
        if SystemsRuntime.Proc.alive?(pid), do: SystemsRuntime.Proc.exit(pid, :kill)
      end)

      settle_receive({:connected, connected})
      conn = %{pid: pid, connected: connected, device_id: credential["device_id"]}
      register(conn, {public, private})
      conn
    end

    conn_a = connect_owned.(group)
    conn_b = connect_owned.(other)
    parent = SystemsRuntime.Proc.self()

    other_member =
      SystemsRuntime.Proc.spawn(fn ->
        :ok = StationTaskIndex.subscribe(group, SystemsRuntime.Proc.self(), "usr_other_member")
        SystemsRuntime.Proc.send(parent, :other_subscribed)

        SystemsRuntime.Proc.receive do
          msg -> SystemsRuntime.Proc.send(parent, {:other_got, msg})
        end
      end)

    on_exit(fn ->
      if SystemsRuntime.Proc.alive?(other_member),
        do: SystemsRuntime.Proc.exit(other_member, :kill)
    end)

    settle_receive(:other_subscribed)
    :ok = StationTaskIndex.subscribe(group, SystemsRuntime.Proc.self(), "usr_owner_lin")
    refute SalixStore.StationTaskIndex.has_unenrolled_device_rows?(group)

    # Initial probe tells the desktop station Salix holds nothing yet.
    assert %{"type" => "response", "result" => %{"epoch" => nil, "through" => 0}} =
             request(conn_a, "own-probe", "task.index", %{
               "epoch" => "e1",
               "since" => 1,
               "through" => 1,
               "rows" => []
             })

    # Reset page stores Group A's tasks, scoped to Group A and stamped with conn_a's device_id.
    assert %{"type" => "response", "result" => %{"epoch" => "e1", "through" => 1}} =
             request(conn_a, "own-a-1", "task.index", reset_page([row("EMBER/10", 1)]))

    assert_received {:station_tasks_invalidated, ^group}
    refute_received {:other_got, _}
    assert SalixStore.StationTaskIndex.has_unenrolled_device_rows?(group)

    # Incremental page works using the socket's held cursor.
    assert %{"type" => "response", "result" => %{"epoch" => "e1", "through" => 2}} =
             request(conn_a, "own-a-2", "task.index", %{
               "epoch" => "e1",
               "since" => 1,
               "through" => 2,
               "rows" => [row("EMBER/11", 2)]
             })

    # The same desktop station resetting Group B does not wipe Group A's rows.
    assert %{"type" => "response", "result" => %{"epoch" => "e1", "through" => 3}} =
             request(conn_b, "own-b-1", "task.index", reset_page([row("EMBER/20", 3)]))

    # Another member (no owned_device_ids) sees nothing; the owner sees only that Group's rows.
    assert StationTaskIndex.list(group) == []

    assert [%{station_id: ^station, thread: "EMBER/20"}] =
             StationTaskIndex.list(other, [conn_b.device_id])

    a_rows = StationTaskIndex.list(group, [conn_a.device_id])
    assert Enum.map(a_rows, & &1.thread) |> Enum.sort() == ["EMBER/10", "EMBER/11"]
    assert Enum.all?(a_rows, &(&1.station_id == station and &1.device_id == conn_a.device_id))
  end

  test "a removed enrolled station cannot fall back to the owned desktop device path", %{
    tenant_id: tenant,
    group_id: group
  } do
    {public, private, station} = station_key()
    {:ok, _station, nil} = Stations.admit(tenant, group, station)
    :ok = Stations.remove(tenant, group, station)

    {:ok, credential} =
      ConnectorTokens.create_group_connector_token(group, tenant, %{
        "meta" => %{"owner_user_id" => "usr_owner_lin"}
      })

    {:ok, pid} = Client.start(credential["token"], SystemsRuntime.Proc.self())

    on_exit(fn ->
      if SystemsRuntime.Proc.alive?(pid), do: SystemsRuntime.Proc.exit(pid, :kill)
    end)

    settle_receive({:connected, connected})
    conn = %{pid: pid, connected: connected, device_id: credential["device_id"]}
    register(conn, {public, private})

    assert %{"type" => "error", "error" => "not_this_group"} =
             request(conn, "removed-station", "task.index", reset_page([row("EMBER/99", 1)]))

    assert StationTaskIndex.list(group, [conn.device_id]) == []
  end

  test "transient directory tuple errors map to retryable rate_limited without crashing encoding" do
    view = %{device_id: "dev_transient", group_id: "grp_transient"}
    transient = {:stillfail_directory_unavailable, "connection pool checkout timeout"}

    {reply, log} =
      ExUnit.CaptureLog.with_log(fn ->
        SalixWeb.ConnectorSocket.index_error_reply("idx-1", "task.index", transient, nil, view)
      end)

    assert reply == %{"id" => "idx-1", "type" => "error", "error" => "rate_limited"}
    assert is_binary(SalixEnv.Protocol.encode(reply))
    assert log =~ "connector index rejected: method=task.index"
    assert log =~ ":stillfail_directory_unavailable"

    {silent_reply, silent_log} =
      ExUnit.CaptureLog.with_log(fn ->
        SalixWeb.ConnectorSocket.index_error_reply(
          "idx-2",
          "task.index",
          :rate_limited,
          nil,
          view
        )
      end)

    assert silent_reply == %{"id" => "idx-2", "type" => "error", "error" => "rate_limited"}
    assert silent_log == ""

    assert SalixWeb.ConnectorSocket.index_error_code(:not_this_group) == "not_this_group"
    assert SalixWeb.ConnectorSocket.index_error_code("invalid_page") == "invalid_page"

    assert SalixWeb.ConnectorSocket.index_error_code({:too_many_tasks, 50_000}) ==
             "too_many_tasks"

    assert SalixWeb.ConnectorSocket.index_error_code({123, :unexpected}) == "internal_error"
  end

  test "run_index_request maps repo errors and pool exits to retryable rate_limited" do
    view = %{device_id: "dev_pool", group_id: "grp_pool"}

    {err_reply, err_log} =
      ExUnit.CaptureLog.with_log(fn ->
        SalixWeb.ConnectorSocket.run_index_request("idx-db", "task.index", nil, view, fn ->
          raise DBConnection.ConnectionError, message: "connection not available"
        end)
      end)

    assert err_reply == %{"id" => "idx-db", "type" => "error", "error" => "rate_limited"}
    assert err_log =~ "connector index rejected: method=task.index"
    assert err_log =~ ":repo_unavailable"

    {exit_reply, exit_log} =
      ExUnit.CaptureLog.with_log(fn ->
        SalixWeb.ConnectorSocket.run_index_request("idx-exit", "stats.index", nil, view, fn ->
          exit({:timeout, :pool_checkout})
        end)
      end)

    assert exit_reply == %{"id" => "idx-exit", "type" => "error", "error" => "rate_limited"}
    assert exit_log =~ "connector index rejected: method=stats.index"
    assert exit_log =~ ":repo_unavailable"

    assert catch_exit(
             SalixWeb.ConnectorSocket.run_index_request("idx-sd", "task.index", nil, view, fn ->
               exit({:shutdown, :closing})
             end)
           ) == {:shutdown, :closing}
  end
end
