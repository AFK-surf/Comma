defmodule SalixAgent.PresentationBoundaryTest do
  use SystemsClock.Case, async: false
  alias SalixAgent.{InternalSession, VisibleReplyPolicy}

  defmodule UnavailableAuthority do
    def authorize(_agent_id, _scope), do: raise("authority unavailable")
  end

  test "pending results preserve repair, successful results complete it, and failures spend the configured budget" do
    previous = SystemsRuntime.get_env(:salix_agent, :visible_reply_repair_budget)
    SystemsRuntime.put_env(:salix_agent, :visible_reply_repair_budget, 2)

    on_exit(fn ->
      if previous == nil,
        do: SystemsRuntime.delete_env(:salix_agent, :visible_reply_repair_budget),
        else: SystemsRuntime.put_env(:salix_agent, :visible_reply_repair_budget, previous)
    end)

    assert VisibleReplyPolicy.transition(:clean, [%{diagnostic_visibility: "model_only"}]) ==
             {:required, 0}

    assert VisibleReplyPolicy.transition({:repair_required, 1}, [%{status: "async_running"}]) ==
             {:required, 1}

    assert VisibleReplyPolicy.transition({:repair_required, 1}, [%{status: "completed"}]) ==
             :completed

    assert VisibleReplyPolicy.transition({:repair_required, 1}, [%{status: "error"}]) ==
             {:exhausted, 2}
  end

  test "help guidance probes neither open visible_reply_repair nor spend repair budget" do
    help_guidance = %{
      name: "help",
      status: "guidance",
      guidance_reason: "not_callable",
      diagnostic_visibility: "model_only"
    }

    assert VisibleReplyPolicy.transition(:clean, [help_guidance]) == :none
    assert VisibleReplyPolicy.transition({:repair_required, 1}, [help_guidance]) == {:required, 1}

    other_guidance = %{
      name: "composio.execute",
      status: "guidance",
      guidance_reason: "invalid_params",
      diagnostic_visibility: "model_only"
    }

    assert VisibleReplyPolicy.transition(:clean, [other_guidance]) == {:required, 0}

    assert VisibleReplyPolicy.transition({:repair_required, 1}, [other_guidance]) ==
             {:exhausted, 2}
  end
end
