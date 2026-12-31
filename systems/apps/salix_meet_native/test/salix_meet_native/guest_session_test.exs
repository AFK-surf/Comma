defmodule SalixMeetNative.GuestSessionTest do
  use ExUnit.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixMeetNative"]

  alias SalixMeetNative.{Codec, Device, GuestSession, Wire}
  alias SalixMeetNative.Events.Event

  @device "spaces/abc/devices/7"
  @operation 1
  @rpc "https://meet.google.com/$rpc/google.rtc.meetings.v1."

  setup context do
    previous = SystemsRuntime.get_env(:salix_meet_native, :rpc_req_options)
    test_pid = self()
    join_state = Map.get(context, :join_state, :DEVICE_JOIN_STATE_JOINED)
    device_resp = Map.get(context, :device_resp, :ok)

    SystemsRuntime.put_env(:salix_meet_native, :rpc_req_options,
      plug: &meet(&1, test_pid, join_state, device_resp)
    )

    on_exit(fn ->
      if previous == nil,
        do: SystemsRuntime.delete_env(:salix_meet_native, :rpc_req_options),
        else: SystemsRuntime.put_env(:salix_meet_native, :rpc_req_options, previous)
    end)
  end

  test "a guest marks itself left with the meeting token its sync loop rolled to" do
    session = start_guest()

    settle_until(fn ->
      receive do
        {:sync, "t1"} -> true
      after
        0 -> false
      end
    end)

    assert :ok = GuestSession.leave(session)
    # `handle_call(:leave, ...)` replies `:ok` before running `leave(:requested)` -> `mark_left`.
    settle_until(fn ->
      receive do
        {:mark_left, "t2"} -> true
      after
        0 -> false
      end
    end)
  end

  # Meet answers 401 to the token the guest registered with once a Sync has rolled it, so the
  # acknowledgement lands only when the running join task moves to the rolled token.
  @tag join_state: :DEVICE_JOIN_STATE_KNOCKING
  test "a knocking guest acknowledges its join prerequisite with the rolled meeting token" do
    start_guest()

    settle_until(fn ->
      receive do
        {:acked, "t2"} -> true
      after
        0 -> false
      end
    end)
  end

  test "initial handoff retries once after a transient 502 and joins" do
    attempts = :counters.new(1, [])

    plug = fn conn ->
      attempt = :counters.add(attempts, 1, 1) |> then(fn :ok -> :counters.get(attempts, 1) end)

      if attempt == 1 do
        Plug.Conn.send_resp(conn, 502, Jason.encode!(%{"stage" => "launch", "reason" => "other"}))
      else
        handoff(conn)
      end
    end

    start_guest(plug)

    settle_until(fn ->
      receive do
        {:sync, "t1"} -> true
      after
        0 -> false
      end
    end)

    assert :counters.get(attempts, 1) == 2
  end

  test "initial handoff stops after one transient retry rather than looping" do
    attempts = :counters.new(1, [])

    plug = fn conn ->
      :counters.add(attempts, 1, 1)
      Plug.Conn.send_resp(conn, 502, Jason.encode!(%{"stage" => "launch", "reason" => "other"}))
    end

    start_guest(plug)

    settle_until(fn ->
      receive do
        {:meet_native, _pid, {:ended, {:token_factory, {:http, 502, "launch", "other", nil}}}} ->
          true
      after
        0 -> false
      end
    end)

    assert :counters.get(attempts, 1) == 2
  end

  # The join service answers a refusal by Meet with a 5xx like its own failures.
  test "initial handoff does not retry when Meet refuses the guest" do
    attempts = :counters.new(1, [])

    plug = fn conn ->
      :counters.add(attempts, 1, 1)

      Plug.Conn.send_resp(
        conn,
        502,
        Jason.encode!(%{"stage" => "handoff", "reason" => "meet-rejected"})
      )
    end

    start_guest(plug)

    settle_until(fn ->
      receive do
        {:meet_native, _pid,
         {:ended, {:token_factory, {:http, 502, "handoff", "meet-rejected", nil}}}} ->
          true
      after
        0 -> false
      end
    end)

    assert :counters.get(attempts, 1) == 1
  end

  @tag device_resp: :invalid
  test "undecodable CreateMeetingDevice response still arms the 10m knock timer" do
    session = start_guest(&handoff/1, knock_timeout_ms: 2_000)
    settle_receive({:sync, "t1"})

    %{attempt: %{transport: transport, sync: sync_pid, knock_timer: knock_timer}} =
      :sys.get_state(session)

    assert knock_timer != nil
    if is_pid(sync_pid), do: Process.exit(sync_pid, :killed)
    send(session, {:meet_transport, transport, {:channel_open, "collections"}})
    assert :sys.get_state(session).attempt.collections_open?
    GenServer.stop(transport, :normal)

    SystemsClock.run_for(2_500)
    settle_receive({:meet_native, _pid, {:ended, :admission_timeout}})
  end

  @tag device_resp: :invalid
  test "non-empty caption promotes self_state to joined and cancels the knock timer" do
    session = start_guest(&handoff/1, knock_timeout_ms: 2_000)
    settle_receive({:sync, "t1"})

    %{attempt: %{sync: sync_pid, transport: transport, knock_timer: knock_timer}} =
      :sys.get_state(session)

    assert is_pid(sync_pid)
    assert knock_timer != nil
    send(session, {:meet_transport, transport, {:channel_open, "collections"}})
    assert :sys.get_state(session).attempt.collections_open?

    send(
      session,
      {:meet_sync, sync_pid,
       {:events, [%Event{type: "caption", payload: %{"text" => "hello team", "final" => true}}]}}
    )

    settle_receive({:meet_native, ^session, {:status, %{self: "joined"}}})

    Process.exit(sync_pid, :killed)
    GenServer.stop(transport, :normal)
    assert GuestSession.status(session).self_state == "joined"
    assert is_nil(:sys.get_state(session).attempt.knock_timer)

    SystemsClock.run_for(2_500)
    refute_received {:meet_native, ^session, {:ended, :admission_timeout}}
  end

  @tag device_resp: :invalid
  test "confirm_admitted from ASR evidence cancels the 10m knock timer without native captions" do
    session = start_guest(&handoff/1, knock_timeout_ms: 2_000)
    settle_receive({:sync, "t1"})

    %{attempt: %{sync: sync_pid, transport: transport, knock_timer: knock_timer}} =
      :sys.get_state(session)

    assert knock_timer != nil
    if is_pid(sync_pid), do: Process.exit(sync_pid, :killed)
    send(session, {:meet_transport, transport, {:channel_open, "collections"}})
    assert :sys.get_state(session).attempt.collections_open?
    GenServer.stop(transport, :normal)

    :ok = GuestSession.confirm_admitted(session)
    settle_receive({:meet_native, ^session, {:status, %{self: "joined"}}})

    assert GuestSession.status(session).self_state == "joined"
    assert is_nil(:sys.get_state(session).attempt.knock_timer)

    SystemsClock.run_for(2_500)
    refute_received {:meet_native, ^session, {:ended, :admission_timeout}}
  end

  @tag device_resp: :invalid
  test "join_complete :joined promotes self_state and notifies subscriber" do
    session = start_guest()
    settle_receive({:sync, "t1"})

    %{attempt: %{id: attempt_id, sync: sync_pid, transport: transport}} = :sys.get_state(session)
    if is_pid(sync_pid), do: Process.exit(sync_pid, :killed)
    send(session, {:meet_transport, transport, {:channel_open, "collections"}})
    assert :sys.get_state(session).attempt.collections_open?
    GenServer.stop(transport, :normal)

    send(session, {:join_complete, attempt_id, :gated, :joined})

    settle_receive({:meet_native, ^session, {:status, %{self: "joined"}}})

    assert GuestSession.status(session).self_state == "joined"
  end

  # Supervised by the test, so it stops before on_exit removes the stubbed
  # Meet transport: it traps exits and would outlive the test.
  defp start_guest(handoff_plug \\ &handoff/1, extra_opts \\ []) do
    start_supervised!(
      {GuestSession,
       [
         url: "https://meet.google.com/abc-defg-hij",
         subscriber: self(),
         captions: [],
         token_factory: [
           url: "https://guest.example/v1/handoff",
           secret: "s",
           req_options: [plug: handoff_plug]
         ]
       ] ++ extra_opts}
    )
  end

  defp handoff(conn) do
    frame = fn type, method, body ->
      %{
        "type" => type,
        "data" => %{
          "url" => @rpc <> method,
          "headers" => %{"x-goog-api-key" => "k"},
          "bodyB64" => Base.encode64(body),
          "userAgent" => "Mozilla/5.0"
        }
      }
    end

    frames = [
      frame.(
        "cmsreq",
        "MediaSessionService/CreateMediaSession",
        fixture("createmediasession-offer.bin.gz")
      ),
      frame.(
        "cmdreq",
        "MeetingDeviceService/CreateMeetingDevice",
        fixture("createmeetingdevice-req.bin")
      ),
      %{"type" => "joinclick"}
    ]

    Plug.Conn.send_resp(conn, 200, Jason.encode!(frames))
  end

  defp meet(conn, test_pid, join_state, device_resp) do
    token = conn |> Plug.Conn.get_req_header("x-goog-meeting-token") |> List.first()

    case conn.path_info |> List.last() do
      "CreateMediaSession" ->
        Plug.Conn.send_resp(conn, 200, fixture("createmediasession-answer.bin"))

      "CreateMeetingDevice" ->
        body =
          case device_resp do
            :invalid -> <<0xFF, 0xFF, 0xFF>>
            :ok -> Codec.encode(%Wire.MeetingDevice{name: @device, join_state: join_state})
          end

        conn
        |> Plug.Conn.put_resp_header("x-goog-meeting-token", "t1")
        |> Plug.Conn.send_resp(200, body)

      "SyncMeetingSpaceCollections" ->
        send(test_pid, {:sync, token})

        conn
        |> Plug.Conn.put_resp_header("x-goog-meeting-token", "t2")
        |> Plug.Conn.send_resp(200, sync_response(join_state))

      "UpdateMeetingDevice" ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        cond do
          body == Device.mark_left_body(@device) ->
            send(test_pid, {:mark_left, token})
            Plug.Conn.send_resp(conn, 200, "")

          token != "t2" ->
            Plug.Conn.send_resp(conn, 401, "")

          body == Device.ack_operation_body(@device, @operation) ->
            send(test_pid, {:acked, token})
            Plug.Conn.send_resp(conn, 200, "")

          true ->
            Plug.Conn.send_resp(conn, 200, "")
        end
    end
  end

  defp sync_response(:DEVICE_JOIN_STATE_JOINED), do: ""

  defp sync_response(join_state) do
    device = %Wire.MeetingDevice{
      name: @device,
      join_state: join_state,
      ack_requirements: [%Wire.AckRequirement{operation: @operation, state: 1}]
    }

    Codec.encode(%Wire.SyncMeetingSpaceCollectionsResponse{
      devices: %Wire.SyncCollection{
        changed: %Wire.SyncCollectionState{
          cursor: %Wire.CollectionCursor{version: 1},
          resource_messages: [Codec.encode(device)]
        }
      }
    })
  end

  defp fixture(name), do: File.read!("test/fixtures/" <> name)
end
