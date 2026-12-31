defmodule SalixMeetNativeTest do
  use ExUnit.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixMeetNative"]

  alias SalixMeetNative.FakeSession

  test "a meeting is joined once cluster-wide, can be left from its id and reports the outcome" do
    test = self()
    meeting_id = "lifecycle-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    request = %{"meeting_id" => meeting_id, "meet_url" => "https://meet.google.com/abc-defg-hij"}

    opts = [
      deliver: fn event -> send(test, {:delivered, event}) && :ok end,
      session_module: FakeSession,
      session: [test_pid: test]
    ]

    assert {:ok, pid, :started} = SalixMeetNative.join(request, opts)
    settle_receive({:fake_session, _session, _})
    assert {:ok, ^pid, :reused} = SalixMeetNative.join(request, opts)
    settle_refute_receive({:fake_session, _, _})

    assert SalixMeetNative.session_status(meeting_id) == {:ok, :live}
    assert meeting_id in SalixMeetNative.list()

    assert :ok = SalixMeetNative.leave(meeting_id)
    settle_receive({:delivered, %{"event_id" => event_id, "status" => "cancelled"}})
    assert event_id == meeting_id <> ":runtime:cancelled"

    ref = Process.monitor(pid)
    settle_receive({:DOWN, ^ref, :process, ^pid, _})
    assert SalixMeetNative.session_status(meeting_id) == {:ok, :none}
    assert SalixMeetNative.leave(meeting_id) == {:error, :not_found}
    assert SalixMeetNative.send_chat(meeting_id, "hi") == {:error, :not_found}
  end

  test "a second meeting id for the same Meet link is refused while the bot runs" do
    test = self()
    url = "https://meet.google.com/xyz-abcd-efg"

    opts = [
      deliver: fn event -> send(test, {:delivered, event}) && :ok end,
      session_module: FakeSession,
      session: [test_pid: test]
    ]

    first = "code-a-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    second = "code-b-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, pid, :started} =
             SalixMeetNative.join(%{"meeting_id" => first, "meet_url" => url}, opts)

    assert {:error, :meet_in_use} =
             SalixMeetNative.join(%{"meeting_id" => second, "meet_url" => url}, opts)

    settle_receive({:fake_session, _session, _})
    settle_refute_receive({:fake_session, _, _})
    assert SalixMeetNative.session_status(second) == {:ok, :none}
    assert :ok = SalixMeetNative.leave(first)
    ref = Process.monitor(pid)
    settle_receive({:DOWN, ^ref, :process, ^pid, _})

    assert {:ok, _pid, :started} =
             SalixMeetNative.join(%{"meeting_id" => second, "meet_url" => url}, opts)

    assert :ok = SalixMeetNative.leave(second)
  end

  test "draining the node makes every local bot leave and deliver before it stops" do
    test = self()
    admitted = "drain-in-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    waiting = "drain-wait-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    opts = [
      deliver: fn event -> send(test, {:delivered, event}) && :ok end,
      session_module: FakeSession,
      session: [test_pid: test]
    ]

    assert {:ok, in_pid, :started} = SalixMeetNative.join(%{"meeting_id" => admitted}, opts)
    settle_receive({:fake_session, session, _})
    FakeSession.emit(session, {:status, %{self: "joined"}})
    settle_receive({:delivered, %{"joiner_event" => %{"status" => "in_meeting"}}})

    assert {:ok, wait_pid, :started} = SalixMeetNative.join(%{"meeting_id" => waiting}, opts)
    settle_receive({:fake_session, _session, _})

    assert :ok = SalixMeetNative.Drain.drain(timeout_ms: 5_000)

    assert_received {:delivered, %{"event_id" => done_id, "status" => "done"}}
    assert done_id == admitted <> ":runtime:done"

    # A bot drained before admission fails the join attempt so the Meeting can
    # be retried elsewhere.
    assert_received {:delivered, %{"event_id" => failed_id, "status" => "failed"} = failed}
    assert failed_id == waiting <> ":runtime:failed"
    assert failed["error"] == "The meeting assistant restarted before it was admitted"

    refute Process.alive?(in_pid)
    refute Process.alive?(wait_pid)
  end

  test "a join without a meeting id is rejected" do
    assert SalixMeetNative.join(%{"meet_url" => "x"}, []) == {:error, :missing_meeting_id}
  end

  test "different groups can join the same Google Meet concurrently as guests while same group is deduplicated" do
    test = self()
    url = "https://meet.google.com/mno-pqrs-tuv"

    opts = [
      deliver: fn event -> send(test, {:delivered, event}) && :ok end,
      session_module: FakeSession,
      session: [test_pid: test]
    ]

    first = "grp-a-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    second = "grp-b-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    dup_first = "grp-a-dup-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, pid1, :started} =
             SalixMeetNative.join(
               %{"meeting_id" => first, "group_id" => "grp_1", "meet_url" => url},
               opts
             )

    assert {:ok, pid2, :started} =
             SalixMeetNative.join(
               %{"meeting_id" => second, "group_id" => "grp_2", "meet_url" => url},
               opts
             )

    assert pid1 != pid2

    assert {:error, :meet_in_use} =
             SalixMeetNative.join(
               %{"meeting_id" => dup_first, "group_id" => "grp_1", "meet_url" => url},
               opts
             )

    assert :ok = SalixMeetNative.leave(first)
    assert :ok = SalixMeetNative.leave(second)
  end

  test "authenticated profile lock prevents two groups from using the same Google profile on one Meet" do
    test = self()
    url = "https://meet.google.com/pro-file-lck"

    first = "prof-a-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    second = "prof-b-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    third = "prof-c-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    opts_profile_a = [
      deliver: fn event -> send(test, {:delivered, event}) && :ok end,
      session_module: FakeSession,
      session: [test_pid: test, profile: "bot-01"]
    ]

    opts_profile_b = [
      deliver: fn event -> send(test, {:delivered, event}) && :ok end,
      session_module: FakeSession,
      session: [test_pid: test, profile: "bot-02"]
    ]

    assert {:ok, _pid1, :started} =
             SalixMeetNative.join(
               %{"meeting_id" => first, "group_id" => "grp_1", "meet_url" => url},
               opts_profile_a
             )

    assert {:error, :meet_in_use} =
             SalixMeetNative.join(
               %{"meeting_id" => second, "group_id" => "grp_2", "meet_url" => url},
               opts_profile_a
             )

    assert {:ok, _pid3, :started} =
             SalixMeetNative.join(
               %{"meeting_id" => third, "group_id" => "grp_2", "meet_url" => url},
               opts_profile_b
             )

    assert :ok = SalixMeetNative.leave(first)
    assert :ok = SalixMeetNative.leave(third)
  end

  test "max_duration_seconds leaves gracefully after admission and delivers done" do
    test = self()
    meeting_id = "maxdur-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    request = %{
      "meeting_id" => meeting_id,
      "group_id" => "grp_dur",
      "meet_url" => "https://meet.google.com/dur-atio-ncp",
      "max_duration_seconds" => 10
    }

    opts = [
      deliver: fn event -> send(test, {:delivered, event}) && :ok end,
      session_module: FakeSession,
      session: [test_pid: test]
    ]

    assert {:ok, pid, :started} = SalixMeetNative.join(request, opts)
    settle_receive({:fake_session, session, _})
    FakeSession.emit(session, {:status, %{self: "joined"}})
    settle_receive({:delivered, %{"joiner_event" => %{"status" => "in_meeting"}}})

    SystemsClock.run_for(10_500)
    settle_receive({:delivered, %{"event_id" => event_id, "status" => "done"}})
    assert event_id == meeting_id <> ":runtime:done"

    ref = Process.monitor(pid)
    settle_receive({:DOWN, ^ref, :process, ^pid, _})
  end

  test "runtime keeps global registration while terminal callback is draining and releases on exit" do
    test = self()
    meeting_id = "drain-hold-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    request = %{"meeting_id" => meeting_id, "meet_url" => "https://meet.google.com/hld-drn-abc"}

    deliver = fn event ->
      send(test, {:deliver_started, self(), event})

      if event["type"] == "meeting_runtime_update" and event["status"] == "done" do
        receive do
          :release_terminal -> :ok
        end
      else
        :ok
      end
    end

    opts = [
      deliver: deliver,
      session_module: FakeSession,
      session: [test_pid: test]
    ]

    assert {:ok, pid, :started} = SalixMeetNative.join(request, opts)
    settle_receive({:fake_session, session, _})
    FakeSession.emit(session, {:status, %{self: "joined"}})
    settle_receive({:deliver_started, _, %{"joiner_event" => %{"status" => "in_meeting"}}})

    FakeSession.emit(session, {:ended, :left})
    settle_receive({:deliver_started, _, %{"joiner_event" => %{"type" => "meeting_ended"}}})

    settle_receive(
      {:deliver_started, deliver_pid, %{"type" => "meeting_runtime_update", "status" => "done"}}
    )

    # While terminal upload is in flight, global registration stays alive so
    # session_status reports :live and leave/1 is idempotent :ok (never :not_found),
    # while retry join/2 refuses to reuse the draining runtime.
    assert SalixMeetNative.session_status(meeting_id) == {:ok, :live}
    assert SalixMeetNative.join_status(meeting_id) == {:ok, :draining}
    assert SalixMeetNative.leave(meeting_id) == :ok
    assert SalixMeetNative.join(request, opts) == {:error, :runtime_draining}
    assert Process.alive?(pid)

    ref = Process.monitor(pid)
    deliver_ref = Process.monitor(deliver_pid)
    send(deliver_pid, :release_terminal)

    receive do
      {:DOWN, ^deliver_ref, :process, ^deliver_pid, :normal} -> :ok
    end

    settle_receive({:DOWN, ^ref, :process, ^pid, :normal})
    assert SalixMeetNative.session_status(meeting_id) == {:ok, :none}
    assert SalixMeetNative.join_status(meeting_id) == {:ok, :none}
  end

  test "runtime refuses join reuse immediately upon receiving :drain" do
    test = self()
    meeting_id = "early-drain-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    request = %{"meeting_id" => meeting_id, "meet_url" => "https://meet.google.com/drn-erl-yab"}

    opts = [
      deliver: fn event ->
        send(test, {:delivered, event})
        :ok
      end,
      session_module: FakeSession,
      session: [test_pid: test, manual_leave: true]
    ]

    assert {:ok, pid, :started} = SalixMeetNative.join(request, opts)
    settle_receive({:fake_session, session, _})
    assert SalixMeetNative.join_status(meeting_id) == {:ok, :active}

    send(pid, :drain)
    settle_until(fn -> :sys.get_state(pid).draining? end)

    assert SalixMeetNative.session_status(meeting_id) == {:ok, :live}
    assert SalixMeetNative.join_status(meeting_id) == {:ok, :draining}
    assert SalixMeetNative.join(request, opts) == {:error, :runtime_draining}

    ref = Process.monitor(pid)
    FakeSession.emit(session, {:ended, :left})
    settle_receive({:DOWN, ^ref, :process, ^pid, :normal})
  end
end
