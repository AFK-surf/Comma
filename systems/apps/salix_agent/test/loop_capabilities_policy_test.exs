defmodule SalixAgent.LoopCapabilitiesPolicyTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Loops.Capabilities
  alias SalixAgent.{CollaborationPolicy, PrivacyCftPolicy}

  defmodule FakeGroupContext do
    def put(group_id, result), do: :persistent_term.put({__MODULE__, group_id}, result)
    def erase(group_id), do: :persistent_term.erase({__MODULE__, group_id})

    def get(group_id, _tenant_id) do
      :persistent_term.get({__MODULE__, group_id}, {:error, :not_found})
    end
  end

  setup do
    prev_group = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, FakeGroupContext)

    on_exit(fn ->
      for gid <- ~w(grp_privacy grp_collab grp_error) do
        FakeGroupContext.erase(gid)
      end

      if is_nil(prev_group),
        do: SystemsRuntime.delete_env(:salix_agent, :group_context_mod),
        else: SystemsRuntime.put_env(:salix_agent, :group_context_mod, prev_group)
    end)

    :ok
  end

  test "non-worker agent Loop in a privacy group resolves to :unbound instead of :ordinary" do
    FakeGroupContext.put("grp_privacy", {:ok, %{"project_kind" => "privacy"}})

    loop = %{agent_id: "agt_1", tenant_id: "ten_1", group_id: "grp_privacy"}
    agent = %{"role" => "router", "purpose" => "comma_workspace_router"}

    policies = Capabilities.loop_round_policies(loop, agent)
    assert policies.privacy_cft_policy == :unbound
    refute PrivacyCftPolicy.organization_context?(policies)
    refute PrivacyCftPolicy.allowed_tool?(policies, "memory.write")
  end

  test "non-worker agent Loop in a collaboration group resolves to :sandbox_restricted and group errors fail closed" do
    FakeGroupContext.put("grp_collab", {:ok, %{"purpose" => "collaboration"}})
    FakeGroupContext.put("grp_error", {:error, :timeout})
    FakeGroupContext.put("grp_gone", {:error, :not_found})

    agent = %{"role" => "router", "purpose" => "comma_workspace_router"}

    collab_policies =
      Capabilities.loop_round_policies(
        %{agent_id: "agt_2", tenant_id: "ten_1", group_id: "grp_collab"},
        agent
      )

    assert collab_policies.collaboration_policy == :sandbox_restricted
    refute CollaborationPolicy.allowed_tool?(collab_policies, "env.exec")

    for group_id <- ["grp_error", "grp_gone"] do
      err_policies =
        Capabilities.loop_round_policies(
          %{agent_id: "agt_3", tenant_id: "ten_1", group_id: group_id},
          agent
        )

      assert err_policies.collaboration_policy == :unresolved
      assert err_policies.privacy_cft_policy == :unresolved
      refute CollaborationPolicy.allowed_tool?(err_policies, "web.search")
      refute PrivacyCftPolicy.allowed_tool?(err_policies, "web.search")
    end
  end
end
