defmodule SalixAgent.AgentActorSessionToolTest do
  @moduledoc false
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  # An external runtime (a CMFT station through `CommaWeb.StationMcp`) names
  # every message a tool call acts on. Those ids must reach the Session's tool
  # execution, where they select the trusted origins the call acts for; the
  # owner command used to drop them on the way.
  test "execute_session_tool carries source_message_ids through the agent owner to the Session fleet" do
    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    session_id = "ses1_0000000000000007301"
    fleet = {SalixAgent.InternalSessionFleet, :execute_tool, 5}

    :erlang.trace_pattern(fleet, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, SystemsRuntime.Proc.self()}])

    try do
      _ =
        SalixAgent.execute_session_tool(
          agent_id,
          session_id,
          "fs.list_files",
          %{"prefix" => "/"},
          source_message_ids: ["src_a", "src_b"]
        )
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern(fleet, false, [:local])
    end

    ref = :erlang.trace_delivered(:all)

    SystemsRuntime.Proc.receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end

    assert_received {:trace, _pid, :call,
                     {SalixAgent.InternalSessionFleet, :execute_tool,
                      [^agent_id, ^session_id, "fs.list_files", %{"prefix" => "/"}, opts]}}

    assert opts[:source_message_ids] == ["src_a", "src_b"]
  end
end
