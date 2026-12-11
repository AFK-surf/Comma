defmodule SalixAgent.BrowserConnectionTest do
  use SystemsClock.Case, async: true
  use SalixAgent.TestSupport.Settle
  alias SalixAgent.Browser.Connection

  defmodule Socket do
    def init(owner), do: {:ok, owner}

    def handle_in({data, _}, owner) do
      SystemsRuntime.Proc.send(owner, {:command, SystemsRuntime.Proc.self(), Jason.decode!(data)})
      {:ok, owner}
    end

    def handle_info({:reply, value}, owner), do: {:push, {:text, Jason.encode!(value)}, owner}
    def handle_info(:disconnect, owner), do: {:stop, :normal, owner}
  end

  defmodule Endpoint do
    def init(owner), do: owner
    def call(conn, owner), do: WebSockAdapter.upgrade(conn, Socket, owner, [])
  end

  setup do
    server =
      start_supervised!(
        {Bandit,
         plug: {Endpoint, SystemsRuntime.Proc.self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    conn =
      start_supervised!(
        {Connection, owner: SystemsRuntime.Proc.self(), url: "ws://127.0.0.1:#{port}/cdp"}
      )

    ready = SystemsRuntime.Task.async(fn -> Connection.command(conn, "Browser.getVersion") end)
    settle_receive({:command, socket, %{"id" => id, "method" => "Browser.getVersion"}})
    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id, "result" => %{}}})
    assert SystemsRuntime.Task.await(ready, :infinity) == {:ok, %{}}
    %{conn: conn}
  end

  test "correlates replies while keeping provider errors out of results", %{conn: conn} do
    first = SystemsRuntime.Task.async(fn -> Connection.command(conn, "Target.getTargets") end)
    settle_receive({:command, socket, %{"id" => first_id}})

    second =
      SystemsRuntime.Task.async(fn ->
        Connection.command(conn, "Page.navigate", %{url: "https://example.com"}, "tab")
      end)

    settle_receive({:command, ^socket, %{"id" => second_id, "sessionId" => "tab"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => second_id, "error" => %{"message" => "wss://private?token=secret"}}}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => first_id, "result" => %{"targetInfos" => []}}}
    )

    assert SystemsRuntime.Task.await(second, :infinity) == {:error, "browser_operation_failed"}
    assert SystemsRuntime.Task.await(first, :infinity) == {:ok, %{"targetInfos" => []}}
  end

  test "disconnect settles a pending action as unknown without replay", %{conn: conn} do
    pending =
      SystemsRuntime.Task.async(fn ->
        Connection.command(conn, "Input.insertText", %{text: "once"}, "tab")
      end)

    settle_receive({:command, socket, %{"method" => "Input.insertText"}})
    monitor = SystemsRuntime.Proc.monitor(conn)
    SystemsRuntime.Proc.send(socket, :disconnect)
    assert SystemsRuntime.Task.await(pending, :infinity) == {:error, :browser_outcome_unknown}
    settle_receive({:DOWN, ^monitor, :process, ^conn, :normal})
    settle_refute_receive({:command, _, _}, 100)
  end

  test "distinguishes pre-execution stale context errors from mid-execution destruction", %{
    conn: conn
  } do
    stale =
      SystemsRuntime.Task.async(fn ->
        Connection.command(conn, "Runtime.evaluate", %{contextId: 1, expression: "1"}, "tab")
      end)

    settle_receive({:command, socket, %{"id" => stale_id, "method" => "Runtime.evaluate"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{"id" => stale_id, "error" => %{"message" => "Cannot find context with specified id"}}}
    )

    assert SystemsRuntime.Task.await(stale, :infinity) == {:error, :stale_context}

    destroyed =
      SystemsRuntime.Task.async(fn ->
        Connection.command(conn, "Runtime.evaluate", %{contextId: 2, expression: "1"}, "tab")
      end)

    settle_receive({:command, ^socket, %{"id" => destroyed_id, "method" => "Runtime.evaluate"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{"id" => destroyed_id, "error" => %{"message" => "Execution context was destroyed."}}}
    )

    assert SystemsRuntime.Task.await(destroyed, :infinity) ==
             {:error, "browser_operation_failed"}
  end

  test "refreshes stale top-level frameId when Page.createIsolatedWorld fails and does not replay runtime exceptions",
       %{conn: conn} do
    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1"},
        frames: %{"s1" => "stale-frame"}
    }

    task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "snapshot", %{"tab_id" => "t1"})
      end)

    # First attempt uses cached stale frameId and receives a CDP error.
    settle_receive(
      {:command, socket,
       %{
         "id" => id1,
         "method" => "Page.createIsolatedWorld",
         "params" => %{"frameId" => "stale-frame"}
       }}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id1, "error" => %{"message" => "No frame for given id found"}}}
    )

    # Fallback refreshes Page.getFrameTree and retries with the new frameId.
    settle_receive({:command, ^socket, %{"id" => id2, "method" => "Page.getFrameTree"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{"id" => id2, "result" => %{"frameTree" => %{"frame" => %{"id" => "fresh-frame"}}}}}
    )

    settle_receive(
      {:command, ^socket,
       %{
         "id" => id3,
         "method" => "Page.createIsolatedWorld",
         "params" => %{"frameId" => "fresh-frame"}
       }}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id3, "result" => %{"executionContextId" => 42}}}
    )

    settle_receive(
      {:command, ^socket,
       %{
         "id" => id4,
         "method" => "Runtime.evaluate",
         "params" => %{"contextId" => 42}
       }}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "id" => id4,
         "result" => %{
           "result" => %{
             "value" => %{
               "url" => "https://example.com/",
               "title" => "Example",
               "text" => "button \"OK\" [e1]",
               "truncated" => false,
               "next" => 2
             }
           }
         }
       }}
    )

    assert {_reply, next_state} = SystemsRuntime.Task.await(task, :infinity)
    assert next_state.frames["s1"] == "fresh-frame"
    assert next_state.worlds["s1"].context_id == 42

    # Next eval in cached world returning exceptionDetails must fail immediately without replaying.
    failing =
      SystemsRuntime.Task.async(fn ->
        try do
          SalixAgent.Browser.Commands.execute(next_state, "snapshot", %{"tab_id" => "t1"})
        catch
          {:browser_error, reason} -> {:error, reason}
        end
      end)

    settle_receive(
      {:command, ^socket,
       %{
         "id" => id5,
         "method" => "Runtime.evaluate",
         "params" => %{"contextId" => 42}
       }}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id5, "result" => %{"exceptionDetails" => %{"text" => "Uncaught"}}}}
    )

    assert {:error, "browser_operation_failed"} = SystemsRuntime.Task.await(failing, :infinity)
    settle_refute_receive({:command, _, _})
  end

  test "Tools.Browser schema exposes depth-2 control-flow nesting and wait.negate" do
    actions_schema = SalixAgent.Tools.Browser.schema("actions")
    top_step = actions_schema["properties"]["steps"]["items"]
    nested_step = top_step["properties"]["steps"]["items"]
    assert "if_visible" in nested_step["properties"]["op"]["enum"]
    assert "repeat_until" in nested_step["properties"]["op"]["enum"]
    leaf_step = nested_step["properties"]["then"]["items"]
    refute "repeat_until" in leaf_step["properties"]["op"]["enum"]

    wait_schema = SalixAgent.Tools.Browser.schema("wait")
    assert Map.has_key?(wait_schema["properties"], "negate")
    assert Map.has_key?(wait_schema["properties"], "diff")
  end
end
