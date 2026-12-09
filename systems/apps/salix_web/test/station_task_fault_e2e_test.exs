defmodule SalixWeb.StationTaskFaultE2ETest do
  @moduledoc """
  Faults in a Task that runs on a station, with the real station: its release
  at `STATION_E2E_APP` connects to this node with a connector token, as a
  coding sandbox's station does (`SALIX_CONNECTOR_JOIN`), and takes the Task.
  Its runtime is the station's own stand-in for the `claude` command line
  (`systems/station/test/fake`), which calls no model. The Router's model is
  `SalixAgent.LLM.Mock`. The Task, its delivery, the station's wire and the
  station's supervision of its runtime are the production ones.

  Each test cuts one turn of the Worker and reads what the Task then holds.
  It waits for what Salix and the runtime tell it, never for a span of time:
  the station's connection, each Message the Task takes, each cut Salix
  counts, and each line the runtime is given. The station writes its own log
  to this run's output.
  """
  use SystemsClock.Case, async: false

  @moduletag :station_release

  alias SalixAgent.LLM.Mock
  alias SalixIM.{ConversationServer, Conversations, TaskConversationInput}

  @fake Path.expand("../../../station/test/fake", __DIR__)
  @interrupted [:salix, :task, :interrupted]

  setup_all do
    app = System.get_env("STATION_E2E_APP") || flunk("STATION_E2E_APP names no station release")
    assert File.exists?(Path.join(app, "mesh/target/release/comma-station"))
    {:ok, app: app}
  end

  setup ctx do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    keys = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_agent, :llm, Mock},
      {:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider},
      {:salix_agent, :visible_reply_mod, Salix.Bindings.AgentVisibleReply},
      {:salix_im, :task_create_mod, Salix.Bindings.AgentConversations},
      {:salix_im, :agent_delivery_mod, Salix.Bindings.IMAgentDelivery},
      {:salix_im, :session_activity_mod, Salix.Bindings.IMSessionActivity},
      {:salix_im, :task_stations_mod, SalixWeb.StationTasks}
    ]

    previous =
      Enum.map(keys, fn {app, key, _value} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    Enum.each(keys, fn {app, key, value} -> SystemsRuntime.put_env(app, key, value) end)

    # A fault that an earlier test left in the store must not fail this one.
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(Mock)

    on_exit(fn ->
      try do
        SalixAgent.TestSupport.stop_all_agents()
        SalixIM.TestSupport.Fleet.stop_all!()
      after
        Enum.each(previous, fn
          {app, key, nil} -> SystemsRuntime.delete_env(app, key)
          {app, key, value} -> SystemsRuntime.put_env(app, key, value)
        end)
      end
    end)

    SalixAgent.TestSupport.configure_platform_models!()

    {:ok, %{"tenant_id" => tenant_id}} =
      Salix.Control.Tenants.create(%{"name" => "Station Task faults"})

    {:ok, %{"group_id" => group_id}} =
      Salix.Control.Groups.create(%{"name" => "Station Task faults"}, tenant_id)

    {:ok, %{"agent_id" => router_id}} =
      SalixAgent.Control.create(
        %{"group_id" => group_id, "name" => "Router", "role" => "router"},
        tenant_id
      )

    {:ok, %{"agent_id" => worker_id}} =
      SalixAgent.Control.create(
        %{"group_id" => group_id, "name" => "Worker", "role" => "worker"},
        tenant_id
      )

    {:ok, _} = Salix.Control.Groups.update(group_id, %{"router_agent_id" => router_id})

    test_pid = self()
    handler = "station-task-faults-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SystemsRuntime.Telemetry.attach(
      handler,
      @interrupted,
      fn _event, _measurements, metadata, _config ->
        SystemsRuntime.Proc.send(test_pid, {:interrupted, metadata.reason})
      end,
      nil
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    station = start_station!(ctx.app, group_id, tenant_id)

    {:ok, station: station, group_id: group_id, router_id: router_id, worker_id: worker_id}
  end

  test "a runtime that is killed during a turn: the Task says so, and the Worker goes on when it is written to again",
       ctx do
    # The Router reads the station's word that the turn was cut, and writes to
    # the Worker again.
    conversation_id =
      start_task!(ctx, "slow:400 post:the report", fn conversation_id ->
        Mock.script([
          {:assistant, "",
           [
             %{
               id: "again",
               name: "call",
               args: %{
                 "tool" => "im_api.internal.send_message",
                 "params" => %{
                   "connect_id" => "internal",
                   "conversation_id" => conversation_id,
                   "content" => [%{"type" => "text", "text" => "post:the report, after the exit"}]
                 }
               }
             }
           ]},
          {:final, "told"}
        ])
      end)

    kill!(turn_started!(ctx.station))

    assert interrupted!() == :turn_exited
    assert [cut, result] = station_posts!(ctx, conversation_id, 2)
    assert get_in(cut, ["metadata", "declared"]) == nil
    assert get_in(result, ["metadata", "declared"]) == "all_done"
    assert text(result) == "the report, after the exit"
    refute_received {:interrupted, _reason}
  end

  test "a runtime whose account is at its limit: the Task says so, and the cut is counted as a rate limit",
       ctx do
    conversation_id = start_task!(ctx, "fail:rate")

    assert interrupted!() == :turn_rate_limit
    assert [cut] = station_posts!(ctx, conversation_id, 1)
    assert get_in(cut, ["metadata", "declared"]) == nil
    assert status(ctx, conversation_id) == "active"
  end

  test "a station that is killed during a turn: its next process takes the turn up, and the result arrives once",
       ctx do
    conversation_id = start_task!(ctx, "slow:100 post:the report")

    turn = turn_started!(ctx.station)
    first = station_pid!(ctx.station)
    kill!(first)

    assert [result] = station_posts!(ctx, conversation_id, 1)
    assert get_in(result, ["metadata", "declared"]) == "all_done"
    assert text(result) == "the report"

    # The turn was not run again: the runtime process that started it ended it.
    assert turn_pids(ctx.station) == [turn]
    assert station_pid!(ctx.station) != first
    refute_received {:interrupted, _reason}
  end

  # -- the Task ----------------------------------------------------------------

  # `reserved` runs with the Task's id before the Task has its first Message.
  defp start_task!(ctx, command, reserved \\ fn _conversation_id -> :ok end) do
    attrs = %{
      "content" => command,
      "client_request_id" => "task",
      "schedule" => %{"schedule_id" => nil, "command" => command},
      "runs_on" => %{"kind" => "station", "device_id" => ctx.station.device_id},
      "session_model" => %{"kind" => "runtime", "provider" => "claude"},
      "initial_message_attrs" => %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router_id,
        "content" => command,
        "metadata" => %{"message_type" => "task_command"},
        "client_request_id" => "delegate-task",
        "created_at" => SystemsClock.system_time(:millisecond)
      }
    }

    assert {:ok, conversation_id} =
             ConversationServer.reserve_task_conversation_id(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    reserved.(conversation_id)

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             TaskConversationInput.create_with_id(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    # Each Message the Task takes from now on is told to this process.
    assert {:ok, _tail} =
             ConversationServer.subscribe_group_conversation(
               ctx.group_id,
               conversation_id,
               SystemsRuntime.Proc.self()
             )

    conversation_id
  end

  defp messages(ctx, conversation_id) do
    {:ok, messages} =
      Conversations.list_group_conversation_messages(ctx.group_id, conversation_id, limit: 200)

    messages
  end

  defp station_posts(messages),
    do: Enum.filter(messages, &(get_in(&1, ["metadata", "kind"]) == "station_task"))

  defp text(message), do: Enum.map_join(message["content"], &(&1["text"] || ""))

  defp status(ctx, conversation_id) do
    {:ok, conversation} =
      Conversations.get_group_conversation_record(ctx.group_id, conversation_id)

    conversation["status"]
  end

  # The station's posts in the Task, once it holds `count` of them.
  defp station_posts!(ctx, conversation_id, count) do
    posts = station_posts(messages(ctx, conversation_id))

    if length(posts) >= count do
      posts
    else
      receive do
        {:conversation_message_created, _group_id, ^conversation_id, _message_id, _seq} ->
          station_posts!(ctx, conversation_id, count)
      end
    end
  end

  # Why Salix counted the Task's work as cut (`salix.tasks.interrupted.total`).
  defp interrupted! do
    receive do
      {:interrupted, reason} -> reason
    end
  end

  # -- the station -------------------------------------------------------------

  defp start_station!(app, group_id, tenant_id) do
    # Short: the station listens on Unix sockets under its data directory.
    # The system makes the directory, with a name of one length that no other
    # run has: `on_exit` ends processes by this name.
    {made, 0} = System.cmd("mktemp", ["-d", Path.join(System.tmp_dir!(), "stf-XXXXXXXX")])
    root = String.trim(made)
    data = Path.join(root, "data")
    File.mkdir_p!(Path.join(data, "homes/cc"))

    File.write!(
      Path.join(data, "config.json"),
      Jason.encode!(%{
        "profiles" => [%{"id" => "cc", "runtime" => "claude", "home" => "homes/cc"}],
        "autoUpdate" => false
      })
    )

    File.write!(Path.join(data, "homes/cc/.credentials.json"), "{}")

    # The runtime's stand-in writes each of its processes to `dump`, and each
    # line it is given to `dump.stdin`, which `tail` tells this process of.
    dump = Path.join(root, "runtime")
    File.write!(dump <> ".stdin", "")

    given =
      Port.open({:spawn_executable, System.find_executable("tail")}, [
        :binary,
        line: 1_000_000,
        args: ["-n", "+1", "-f", dump <> ".stdin"]
      ])

    {:ok, %{"token" => token, "device_id" => device_id}} =
      SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
        "name" => "Station",
        "alias" => "station"
      })

    # Salix says so when the station's connection can be used
    # (`SalixWeb.ConnectorRecovery.notify_ready/1`).
    ready = "connector-ready:#{tenant_id}:#{group_id}:#{device_id}"
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, ready)

    Port.open({:spawn_executable, Path.join(app, "mesh/target/release/comma-station")}, [
      :binary,
      args: [
        "run",
        "--app",
        app,
        "--data",
        data,
        "--with-parent",
        "--",
        "--server",
        SalixWeb.Application.base_url(),
        "--name",
        "Station",
        "--connector-token",
        token,
        "--state-root",
        root,
        "--root",
        root
      ],
      env: [
        {~c"PATH", String.to_charlist(@fake <> ":" <> System.fetch_env!("PATH"))},
        {~c"COMMA_STATION_NO_DISCOVERY", ~c"1"},
        # In its workspace while its connection runs, as a coding sandbox's station is.
        {~c"SALIX_CONNECTOR_JOIN", ~c"1"},
        {~c"FAKE_DUMP", String.to_charlist(dump)},
        {~c"SALIX_API_TOKEN", false},
        {~c"SALIX_CONNECTOR_TOKEN", false}
      ]
    ])

    # The station's launcher ends with this test's process. Its own process,
    # the runtimes it left with their runners and `tail` name `root`.
    on_exit(fn ->
      System.cmd("pkill", ["-9", "-f", root], stderr_to_stdout: true)
      File.rm_rf(root)
    end)

    receive do
      {:connector_ready, ^ready, _target} -> :ok
    end

    %{data: data, dump: dump, given: given, device_id: device_id}
  end

  # The runtime processes that ran a turn, oldest first.
  defp turn_pids(station) do
    for line <- station.dump |> File.read!() |> String.split("\n", trim: true),
        %{"argv" => argv, "pid" => pid} = Jason.decode!(line),
        "-p" in argv,
        do: pid
  end

  # The runtime process of the turn that has just been given its Message.
  defp turn_started!(%{given: given} = station) do
    receive do
      {^given, {:data, {:eol, line}}} ->
        case Jason.decode(line) do
          {:ok, %{"type" => "user"}} -> List.last(turn_pids(station))
          _other -> turn_started!(station)
        end
    end
  end

  # The station's own process, which its launcher starts and watches.
  defp station_pid!(station) do
    %{"pid" => pid} = station.data |> Path.join("run/hub.json") |> File.read!() |> Jason.decode!()
    pid
  end

  defp kill!(pid),
    do:
      assert({_, 0} = System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true))
end
