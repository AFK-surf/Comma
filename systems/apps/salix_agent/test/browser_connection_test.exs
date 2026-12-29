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

  defp attach_session!(conn, session_id) do
    task =
      SystemsRuntime.Task.async(fn ->
        Connection.command(conn, "Target.attachToTarget", %{targetId: "t1", flatten: true})
      end)

    settle_receive({:command, socket, %{"id" => id, "method" => "Target.attachToTarget"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id, "result" => %{"sessionId" => session_id}}}
    )

    assert {:ok, %{"sessionId" => ^session_id}} = SystemsRuntime.Task.await(task, :infinity)
    socket
  end

  test "never permanently drops a 40ms tail screencast frame and notifies subscribers", %{
    conn: conn
  } do
    socket = attach_session!(conn, "s1")
    assert :ok = Connection.subscribe_frames(conn, "s1", SystemsRuntime.Proc.self())

    # Frame 1 at t=0ms
    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "s1",
         "params" => %{"data" => "frame-1", "sessionId" => 1, "metadata" => %{}}
       }}
    )

    settle_receive({:command, ^socket, %{"method" => "Page.screencastFrameAck"}})
    settle_receive({:browser_frame, "s1", seq1})
    assert Connection.frame(conn, "s1", SystemsRuntime.Proc.self())["data"] == "frame-1"

    # Frame 2 at t=40ms (would have been dropped forever by the old 100ms filter)
    settle_after(40)

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "s1",
         "params" => %{"data" => "frame-2", "sessionId" => 2, "metadata" => %{}}
       }}
    )

    settle_receive({:command, ^socket, %{"method" => "Page.screencastFrameAck"}})
    settle_receive({:browser_frame, "s1", seq2})
    assert seq2 > seq1
    assert Connection.frame(conn, "s1", SystemsRuntime.Proc.self())["data"] == "frame-2"

    # Frame 3 within 10ms (< 33ms throttle) is still stored and flushed via tail timer
    settle_after(10)

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "s1",
         "params" => %{"data" => "frame-3", "sessionId" => 3, "metadata" => %{}}
       }}
    )

    settle_receive({:command, ^socket, %{"method" => "Page.screencastFrameAck"}})
    assert Connection.frame(conn, "s1")["data"] == "frame-3"
    settle_after(30)
    settle_receive({:browser_frame, "s1", seq3})
    assert seq3 > seq2
  end

  test "slow subscriber receives at most one in-flight frame wakeup until it reads the frame", %{
    conn: conn
  } do
    socket = attach_session!(conn, "s1")
    me = SystemsRuntime.Proc.self()
    assert :ok = Connection.subscribe_frames(conn, "s1", me)

    for {i, delay} <- [{1, 0}, {2, 40}, {3, 40}] do
      if delay > 0, do: settle_after(delay)

      SystemsRuntime.Proc.send(
        socket,
        {:reply,
         %{
           "method" => "Page.screencastFrame",
           "sessionId" => "s1",
           "params" => %{"data" => "f-#{i}", "sessionId" => i, "metadata" => %{}}
         }}
      )

      settle_receive({:command, ^socket, %{"method" => "Page.screencastFrameAck"}})
    end

    # Only the first wakeup is in the mailbox; frames 2 and 3 did not pile up.
    settle_receive({:browser_frame, "s1", seq1})
    settle_refute_receive({:browser_frame, "s1", _}, 50)

    # Reading the frame with subscriber_pid clears pending and returns latest frame 3.
    assert Connection.frame(conn, "s1", me)["data"] == "f-3"

    # Subsequent frame now delivers a fresh wakeup.
    settle_after(40)

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "s1",
         "params" => %{"data" => "f-4", "sessionId" => 4, "metadata" => %{}}
       }}
    )

    settle_receive({:command, ^socket, %{"method" => "Page.screencastFrameAck"}})
    settle_receive({:browser_frame, "s1", seq4})
    assert seq4 > seq1
  end

  test "Target.detachedFromTarget notifies subscribers with :browser_detached", %{conn: conn} do
    socket = attach_session!(conn, "s1")
    assert :ok = Connection.subscribe_frames(conn, "s1", SystemsRuntime.Proc.self())

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Target.detachedFromTarget",
         "params" => %{"sessionId" => "s1"}
       }}
    )

    settle_receive({:browser_detached, "s1"})
  end

  test "Page.frameNavigated on a normal session remembers origin and advances load phase to :loading",
       %{conn: conn} do
    socket = attach_session!(conn, "s1")

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.frameStartedLoading",
         "sessionId" => "s1",
         "params" => %{"frameId" => "f1"}
       }}
    )

    settle_until(fn -> Connection.load(conn, "s1", "f1") == {1, :navigating} end)

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.frameNavigated",
         "sessionId" => "s1",
         "params" => %{
           "frame" => %{"id" => "f1", "securityOrigin" => "https://nav.example.com"}
         }
       }}
    )

    settle_until(fn -> Connection.load(conn, "s1", "f1") == {1, :loading} end)
    assert {:ok, origins, _, _} = Connection.origins(conn)
    assert "https://nav.example.com" in origins
  end

  test "stream_stop clears viewers even while a JavaScript dialog is open", %{conn: conn} do
    socket = attach_session!(conn, "s1")

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "alert", "message" => "blocked", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> not is_nil(Connection.dialog(conn, "s1")) end)

    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1"},
        viewers: %{"t1" => MapSet.new(["v1"])}
    }

    assert {%{"streaming" => false}, next_state} =
             SalixAgent.Browser.Commands.execute(state, "stream_stop", %{
               "tab_id" => "t1",
               "viewer_id" => "v1"
             })

    assert MapSet.size(next_state.viewers["t1"]) == 0
    assert is_nil(Connection.frame(conn, "s1"))
  end

  test "input supports batched inputs and stops cleanly when a dialog opens", %{conn: conn} do
    socket = attach_session!(conn, "s1")

    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1"}
    }

    # Batch of 3 events where event 2 triggers a JS dialog; event 3 must not be dispatched.
    batch_task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "input", %{
          "tab_id" => "t1",
          "inputs" => [
            %{"type" => "mouseMoved", "x" => 10, "y" => 20},
            %{
              "type" => "mousePressed",
              "x" => 10,
              "y" => 20,
              "button" => "left",
              "clickCount" => 1
            },
            %{
              "type" => "mouseReleased",
              "x" => 10,
              "y" => 20,
              "button" => "left",
              "clickCount" => 1
            }
          ]
        })
      end)

    settle_receive(
      {:command, ^socket,
       %{
         "id" => id1,
         "method" => "Input.dispatchMouseEvent",
         "params" => %{"type" => "mouseMoved"}
       }}
    )

    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id1, "result" => %{}}})

    settle_receive(
      {:command, ^socket,
       %{
         "id" => _id2,
         "method" => "Input.dispatchMouseEvent",
         "params" => %{"type" => "mousePressed"}
       }}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "alert", "message" => "boom", "defaultPrompt" => ""}
       }}
    )

    assert {result, next_state} = SystemsRuntime.Task.await(batch_task, :infinity)

    assert %{
             "accepted" => 2,
             "triggered_dialog" => true,
             "dialog" => %{
               "id" => dialog_id,
               "type" => "alert",
               "message" => "boom",
               "default_prompt" => ""
             }
           } = result

    assert is_binary(dialog_id) and dialog_id != ""
    assert next_state.active_tab_id == "t1"
    settle_refute_receive({:command, _, %{"method" => "Input.dispatchMouseEvent"}}, 50)

    # Subsequent batch while dialog is already open dispatches 0 commands and reports dialog_open.
    assert {already_open, _} =
             SalixAgent.Browser.Commands.execute(next_state, "input", %{
               "tab_id" => "t1",
               "inputs" => [%{"type" => "mouseMoved", "x" => 5, "y" => 5}]
             })

    assert %{
             "accepted" => 0,
             "dialog_open" => true,
             "dialog" => %{
               "id" => ^dialog_id,
               "type" => "alert",
               "message" => "boom",
               "default_prompt" => ""
             }
           } = already_open

    # Single input while dialog is already open also reports dialog_open.
    assert {single_open, _} =
             SalixAgent.Browser.Commands.execute(next_state, "input", %{
               "tab_id" => "t1",
               "input" => %{"type" => "mouseMoved", "x" => 5, "y" => 5}
             })

    assert %{
             "accepted" => false,
             "dialog_open" => true,
             "dialog" => %{
               "id" => ^dialog_id,
               "type" => "alert",
               "message" => "boom",
               "default_prompt" => ""
             }
           } = single_open
  end

  test "batched inputs validate all items up front with zero partial execution on invalid item",
       %{
         conn: conn
       } do
    _socket = attach_session!(conn, "s1")

    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1"}
    }

    result =
      try do
        SalixAgent.Browser.Commands.execute(state, "input", %{
          "tab_id" => "t1",
          "inputs" => [
            %{"type" => "mouseMoved", "x" => 10, "y" => 20},
            %{"type" => "mouseMoved", "x" => 99_999, "y" => 20}
          ]
        })
      catch
        {:browser_error, reason} -> {:error, reason}
      end

    assert {:error, "invalid_input"} = result

    settle_refute_receive({:command, _, %{"method" => "Input.dispatchMouseEvent"}}, 50)
  end

  test "stream_start with open dialog defers screencast, release_keys defers release, and closing dialog resumes both",
       %{conn: conn} do
    socket = attach_session!(conn, "s1")

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "prompt", "message" => "Enter", "defaultPrompt" => "x"}
       }}
    )

    settle_until(fn -> not is_nil(Connection.dialog(conn, "s1")) end)

    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1", "t2" => "s2"},
        active_tab_id: "t2"
    }

    # stream_start succeeds without 403, does not change active_tab_id, and marks screencast_pending.
    assert {%{"streaming" => true}, state} =
             SalixAgent.Browser.Commands.execute(state, "stream_start", %{
               "tab_id" => "t1",
               "viewer_id" => "v1"
             })

    assert state.active_tab_id == "t2"
    assert MapSet.member?(state.viewers["t1"], "v1")
    assert MapSet.member?(state.screencast_pending, "t1")
    settle_refute_receive({:command, _, %{"method" => "Page.startScreencast"}}, 50)

    # release_keys during dialog records pending_release.
    assert {%{"released" => true}, state} =
             SalixAgent.Browser.Commands.execute(state, "release_keys", %{"tab_id" => "t1"})

    assert MapSet.member?(state.pending_release, "s1")

    # dialog rejects invalid/missing action.
    bad_action =
      try do
        SalixAgent.Browser.Commands.execute(state, "dialog", %{
          "tab_id" => "t1",
          "action" => "bogus"
        })
      catch
        {:browser_error, reason} -> {:error, reason}
      end

    assert {:error, "invalid_input"} = bad_action

    # dialog accept with empty prompt_text forwards promptText: "" and resumes both release_keys and screencast.
    dialog_task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "dialog", %{
          "tab_id" => "t1",
          "action" => "accept",
          "prompt_text" => ""
        })
      end)

    settle_receive(
      {:command, ^socket,
       %{
         "id" => id_dialog,
         "method" => "Page.handleJavaScriptDialog",
         "params" => %{"accept" => true, "promptText" => ""}
       }}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"method" => "Page.javascriptDialogClosed", "sessionId" => "s1", "params" => %{}}}
    )

    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_dialog, "result" => %{}}})

    # Deferred release_keys (4 keyUps + 3 mouseReleased) then deferred Page.startScreencast.
    for _ <- 1..4 do
      settle_receive({:command, ^socket, %{"id" => id_k, "method" => "Input.dispatchKeyEvent"}})
      SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_k, "result" => %{}}})
    end

    for _ <- 1..3 do
      settle_receive({:command, ^socket, %{"id" => id_m, "method" => "Input.dispatchMouseEvent"}})

      SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_m, "result" => %{}}})
    end

    settle_receive({:command, ^socket, %{"id" => id_sc, "method" => "Page.startScreencast"}})
    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_sc, "result" => %{}}})

    # Receipt observe -> fail cleanly with snapshot_error or return receipt.
    settle_receive({:command, ^socket, %{"id" => id_ft, "method" => "Page.getFrameTree"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_ft, "error" => %{"message" => "skip"}}}
    )

    settle_receive({:command, ^socket, %{"id" => id_ti, "method" => "Target.getTargetInfo"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_ti, "result" => %{"targetInfo" => %{"url" => "https://example.com"}}}}
    )

    assert {%{"handled_dialog" => %{"type" => "prompt"}}, next_state} =
             SystemsRuntime.Task.await(dialog_task, :infinity)

    refute MapSet.member?(next_state.pending_release, "s1")
    refute MapSet.member?(next_state.screencast_pending, "t1")
  end

  test "actions batch reports navigation_failed as failed_step instead of aborting", %{conn: conn} do
    socket = attach_session!(conn, "s1")

    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1"}
    }

    task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "actions", %{
          "tab_id" => "t1",
          "observe" => false,
          "steps" => [%{"op" => "navigate", "url" => "https://bad.invalid"}]
        })
      end)

    settle_receive({:command, ^socket, %{"id" => id_nav, "method" => "Page.navigate"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_nav, "result" => %{"errorText" => "net::ERR_NAME_NOT_RESOLVED"}}}
    )

    settle_receive({:command, ^socket, %{"id" => id_ti, "method" => "Target.getTargetInfo"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_ti, "result" => %{"targetInfo" => %{"url" => "about:blank"}}}}
    )

    assert {%{"steps_completed" => 0, "failed_step" => %{"error" => "navigation_failed"}}, _} =
             SystemsRuntime.Task.await(task, :infinity)
  end

  test "dialog rejects stale dialog_id and stops active screencast after dialog closes with zero viewers",
       %{conn: conn} do
    socket = attach_session!(conn, "s1")

    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1"}
    }

    # Start screencast normally so t1 enters screencast_active.
    start_task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "stream_start", %{
          "tab_id" => "t1",
          "viewer_id" => "v1"
        })
      end)

    settle_receive({:command, ^socket, %{"id" => id_start, "method" => "Page.startScreencast"}})
    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_start, "result" => %{}}})
    assert {%{"streaming" => true}, state} = SystemsRuntime.Task.await(start_task, :infinity)
    assert MapSet.member?(state.screencast_active, "t1")

    # Open a dialog; last viewer stops stream while dialog is open -> screencast_active retained.
    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "alert", "message" => "First", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> not is_nil(Connection.dialog(conn, "s1")) end)
    first_id = Connection.dialog(conn, "s1")["id"]

    assert {%{"streaming" => false}, state} =
             SalixAgent.Browser.Commands.execute(state, "stream_stop", %{
               "tab_id" => "t1",
               "viewer_id" => "v1"
             })

    assert MapSet.size(state.viewers["t1"]) == 0
    assert MapSet.member?(state.screencast_active, "t1")

    # Stale dialog_id is rejected with invalid_input.
    stale_res =
      try do
        SalixAgent.Browser.Commands.execute(state, "dialog", %{
          "tab_id" => "t1",
          "action" => "accept",
          "dialog_id" => "stale-id-999"
        })
      catch
        {:browser_error, reason} -> {:error, reason}
      end

    assert {:error, "invalid_input"} = stale_res

    # Matching dialog_id succeeds and automatically stops the lingering active screencast.
    dialog_task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "dialog", %{
          "tab_id" => "t1",
          "action" => "accept",
          "dialog_id" => first_id
        })
      end)

    settle_receive(
      {:command, ^socket, %{"id" => id_dlg, "method" => "Page.handleJavaScriptDialog"}}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"method" => "Page.javascriptDialogClosed", "sessionId" => "s1", "params" => %{}}}
    )

    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_dlg, "result" => %{}}})

    settle_receive({:command, ^socket, %{"id" => id_stop, "method" => "Page.stopScreencast"}})
    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_stop, "result" => %{}}})

    settle_receive({:command, ^socket, %{"id" => id_ft, "method" => "Page.getFrameTree"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_ft, "error" => %{"message" => "skip"}}}
    )

    settle_receive({:command, ^socket, %{"id" => id_ti, "method" => "Target.getTargetInfo"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_ti, "result" => %{"targetInfo" => %{"url" => "https://example.com"}}}}
    )

    assert {%{"handled_dialog" => %{"id" => ^first_id}}, next_state} =
             SystemsRuntime.Task.await(dialog_task, :infinity)

    refute MapSet.member?(next_state.screencast_active, "t1")
  end

  test "Connection.handle_dialog atomically rejects stale dialog_id without sending CDP, and Tools.Browser declares optional dialog_id",
       %{conn: conn} do
    socket = attach_session!(conn, "s1")

    schema = SalixAgent.Tools.Browser.schema("dialog")
    assert Map.has_key?(schema["properties"], "dialog_id")
    refute "dialog_id" in schema["required"]

    # Dialog 1 opens, closes, and Dialog 2 opens with a new id.
    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "alert", "message" => "First", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> not is_nil(Connection.dialog(conn, "s1")) end)
    first_id = Connection.dialog(conn, "s1")["id"]

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"method" => "Page.javascriptDialogClosed", "sessionId" => "s1", "params" => %{}}}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "confirm", "message" => "Second", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn ->
      case Connection.dialog(conn, "s1") do
        %{"id" => id} -> id != first_id
        _ -> false
      end
    end)

    second_id = Connection.dialog(conn, "s1")["id"]

    # Stale dialog_id is rejected atomically inside Connection without sending CDP.
    assert {:error, "invalid_input"} = Connection.handle_dialog(conn, "s1", true, nil, first_id)

    # Matching dialog_id sends only standard CDP params (no dialog_id key).
    task =
      SystemsRuntime.Task.async(fn ->
        Connection.handle_dialog(conn, "s1", true, nil, second_id)
      end)

    settle_receive(
      {:command, ^socket,
       %{"id" => id_dlg, "method" => "Page.handleJavaScriptDialog", "params" => params}}
    )

    assert params == %{"accept" => true}
    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_dlg, "result" => %{}}})
    assert {:ok, %{}} = SystemsRuntime.Task.await(task, :infinity)
  end

  test "in-flight Page.startScreencast preempted by dialog keeps screencast_active and auto-stops after dialog closes with zero viewers",
       %{conn: conn} do
    socket = attach_session!(conn, "s1")

    state = %{
      SalixAgent.Browser.Commands.new(conn, 5_000)
      | tabs: %{"t1" => "s1"}
    }

    start_task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "stream_start", %{
          "tab_id" => "t1",
          "viewer_id" => "v1"
        })
      end)

    # Page.startScreencast is in flight when a JS dialog opens.
    settle_receive({:command, ^socket, %{"id" => _id_start, "method" => "Page.startScreencast"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "alert", "message" => "Preempted", "defaultPrompt" => ""}
       }}
    )

    assert {%{"streaming" => true}, state} = SystemsRuntime.Task.await(start_task, :infinity)
    assert MapSet.member?(state.screencast_pending, "t1")
    assert MapSet.member?(state.screencast_active, "t1")

    # Viewer leaves while dialog is still open -> stopScreencast blocked -> screencast_active retained.
    assert {%{"streaming" => false}, state} =
             SalixAgent.Browser.Commands.execute(state, "stream_stop", %{
               "tab_id" => "t1",
               "viewer_id" => "v1"
             })

    assert MapSet.size(state.viewers["t1"]) == 0
    assert MapSet.member?(state.screencast_active, "t1")

    # Closing dialog automatically stops the lingering screencast.
    dialog_id = Connection.dialog(conn, "s1")["id"]

    dialog_task =
      SystemsRuntime.Task.async(fn ->
        SalixAgent.Browser.Commands.execute(state, "dialog", %{
          "tab_id" => "t1",
          "action" => "accept",
          "dialog_id" => dialog_id
        })
      end)

    settle_receive(
      {:command, ^socket, %{"id" => id_dlg, "method" => "Page.handleJavaScriptDialog"}}
    )

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"method" => "Page.javascriptDialogClosed", "sessionId" => "s1", "params" => %{}}}
    )

    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_dlg, "result" => %{}}})

    settle_receive({:command, ^socket, %{"id" => id_stop, "method" => "Page.stopScreencast"}})
    SystemsRuntime.Proc.send(socket, {:reply, %{"id" => id_stop, "result" => %{}}})

    settle_receive({:command, ^socket, %{"id" => id_ft, "method" => "Page.getFrameTree"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_ft, "error" => %{"message" => "skip"}}}
    )

    settle_receive({:command, ^socket, %{"id" => id_ti, "method" => "Target.getTargetInfo"}})

    SystemsRuntime.Proc.send(
      socket,
      {:reply, %{"id" => id_ti, "result" => %{"targetInfo" => %{"url" => "https://example.com"}}}}
    )

    assert {%{"handled_dialog" => %{"id" => ^dialog_id}}, next_state} =
             SystemsRuntime.Task.await(dialog_task, :infinity)

    refute MapSet.member?(next_state.screencast_active, "t1")
  end

  test "Agent omitting dialog_id still rejects A->B dialog swap atomically without confirming B",
       %{conn: conn} do
    socket = attach_session!(conn, "s1")

    # Open Dialog A.
    SystemsRuntime.Proc.send(
      socket,
      {:reply,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "s1",
         "params" => %{"type" => "alert", "message" => "Dialog A", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> not is_nil(Connection.dialog(conn, "s1")) end)
    id_a = Connection.dialog(conn, "s1")["id"]

    # Proxy conn: forwards calls to real conn, but on the {:dialog, "s1"} read inside
    # Commands.execute("dialog"), swaps Dialog A -> Dialog B on the real conn before
    # returning Dialog A, proving Commands passes dialog["id"] to Connection.handle_dialog.
    {:ok, proxy} =
      SystemsRuntime.Task.start_link(fn ->
        loop = fn loop, swapped? ->
          receive do
            {:"$gen_call", from, {:dialog, "s1"} = req} when not swapped? ->
              dialog_a = GenServer.call(conn, req)

              SystemsRuntime.Proc.send(
                socket,
                {:reply,
                 %{
                   "method" => "Page.javascriptDialogClosed",
                   "sessionId" => "s1",
                   "params" => %{}
                 }}
              )

              SystemsRuntime.Proc.send(
                socket,
                {:reply,
                 %{
                   "method" => "Page.javascriptDialogOpening",
                   "sessionId" => "s1",
                   "params" => %{
                     "type" => "confirm",
                     "message" => "Dialog B",
                     "defaultPrompt" => ""
                   }
                 }}
              )

              wait_swap = fn wait_swap ->
                case Connection.dialog(conn, "s1") do
                  %{"id" => id} when id != id_a -> :ok
                  _ -> wait_swap.(wait_swap)
                end
              end

              wait_swap.(wait_swap)
              GenServer.reply(from, dialog_a)
              loop.(loop, true)

            {:"$gen_call", from, req} ->
              GenServer.reply(from, GenServer.call(conn, req))
              loop.(loop, swapped?)

            :stop ->
              :ok
          end
        end

        loop.(loop, false)
      end)

    on_exit(fn -> SystemsRuntime.Proc.send(proxy, :stop) end)

    state = %{
      SalixAgent.Browser.Commands.new(proxy, 5_000)
      | tabs: %{"t1" => "s1"}
    }

    res =
      try do
        # Agent omits dialog_id completely.
        SalixAgent.Browser.Commands.execute(state, "dialog", %{
          "tab_id" => "t1",
          "action" => "accept"
        })
      catch
        {:browser_error, reason} -> {:error, reason}
      end

    assert {:error, "invalid_input"} = res
    # Dialog B was NOT confirmed and remains open.
    assert %{"message" => "Dialog B", "id" => id_b} = Connection.dialog(conn, "s1")
    assert id_b != id_a
  end
end
