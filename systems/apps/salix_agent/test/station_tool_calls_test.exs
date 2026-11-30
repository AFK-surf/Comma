defmodule SalixAgent.StationToolCallsTest do
  @moduledoc """
  The bounds of a station's registry tool calls
  (`SalixAgent.StationToolCalls`), and the sealed origin they carry. Calls
  that reach a tool are covered with a real sandbox in
  `SalixWeb.StationToolCallsTest`.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{Principal, StationToolCalls}

  @ref %{
    tenant_id: "tnt_1",
    group_id: "grp_1",
    agent_id: "agt_worker",
    conversation_id: "cnv_1",
    device_id: "dev-sbx-cnv_1",
    session: "ember:c-1",
    requester: "usr_1"
  }

  test "arguments over 1 MiB are refused before any dispatch" do
    big = %{"path" => "/a.txt", "content" => String.duplicate("x", 1024 * 1024 + 1)}
    assert {:refused, "args_too_large", _} = StationToolCalls.call(@ref, "fs.write_file", big)
  end

  test "a call's deadline is its tool's own timeout, so a long env.exec is answered" do
    assert StationToolCalls.deadline_ms("env.exec", %{"command" => "make", "timeout" => 600}) >
             600_000

    assert StationToolCalls.deadline_ms("env.exec", %{"timeout" => 100_000}) <= 19 * 60_000

    assert StationToolCalls.deadline_ms("fs.read_file", %{"path" => "/a"}) ==
             SalixAgent.Tools.tool_timeout_ms("fs.read_file", %{}) + 5_000
  end

  test "a station with its calls in flight is refused another" do
    for _ <- 1..StationToolCalls.max_in_flight(),
        do:
          {:ok, _} =
            SystemsRuntime.Registry.register(StationToolCalls.registry(), @ref.device_id, :call)

    assert {:refused, "too_many_calls", _} = StationToolCalls.call(@ref, "help", %{})
    # A refused call holds no slot of its own.
    assert length(SystemsRuntime.Registry.lookup(StationToolCalls.registry(), @ref.device_id)) ==
             StationToolCalls.max_in_flight()

    # Another station's slots are its own.
    refute match?(
             {:refused, "too_many_calls", _},
             StationToolCalls.call(%{@ref | device_id: "dev-sbx-other"}, "fs.read_file", %{
               "path" => "/none"
             })
           )
  end

  test "the origin is the delegated principal: the Task's requester, keyed by the station" do
    assert %{
             "provider" => "schedule",
             "schedule_id" => "station:dev-sbx-cnv_1",
             "device_id" => "dev-sbx-cnv_1",
             "authority" => %{"integrity" => "command", "principal" => principal}
           } = origin = Principal.station_origin("dev-sbx-cnv_1", "usr_1")

    assert {:ok, {:schedule, "station:dev-sbx-cnv_1", {:comma_user, "usr_1"}}} =
             Principal.decode(principal)

    # What `Principal.from_origin/1` reads back is the requester, not the Worker.
    assert Principal.from_origin(origin) ==
             {:schedule, "station:dev-sbx-cnv_1", {:comma_user, "usr_1"}}

    assert Principal.station_origin("", "usr_1") == nil
    assert Principal.station_origin("dev-sbx-cnv_1", nil) == nil
  end
end
