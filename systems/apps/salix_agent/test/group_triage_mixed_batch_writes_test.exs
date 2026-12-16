defmodule SalixAgent.GroupTriageMixedBatchWritesTest do
  @moduledoc """
  Scheduled, human, and internal turns batched together with a `group_triage`
  input may still write workspace files, memory, and skills, while the Group's
  memory-writer policy (`SalixAgent.Tools.Memory`) continues to reject
  unauthorized writers.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentWorkspace, SkillStore, ToolDisclosure, Tools, WorkspaceEvents}
  alias SalixStore.S3

  @session_id "ses1_0000000000000000928"
  @triage_id "im_provider:slack:imc_1:triage:bat_1"

  defmodule RestrictedMemoryGroupContext do
    @moduledoc false
    @behaviour SalixAgent.GroupContext

    @impl true
    def list(_tenant_id), do: []

    @impl true
    def get(group_id, tenant_id) do
      {:ok,
       %{
         "group_id" => group_id,
         "tenant_id" => tenant_id,
         "memory_writers" => %{"restricted" => true, "writers" => []}
       }}
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    previous_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, previous_backend)

      if is_nil(previous_group_context) do
        SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
      else
        SystemsRuntime.put_env(:salix_agent, :group_context_mod, previous_group_context)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        name: "AI colleague",
        role: "router",
        system_prompt: ""
      })

    agent_id = router["agent_id"]

    base =
      %{
        agent_id: agent_id,
        tenant_id: tenant_id,
        group_id: group_id,
        session_id: @session_id,
        role: "router",
        runtime_kind: :internal
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    base = Map.put(base, :tool_disclosure, ToolDisclosure.materialize("router", :internal, base))
    %{agent_id: agent_id, group_id: group_id, base: base}
  end

  defp triage_origin(context) do
    %{
      "provider" => "slack",
      "source_actor_type" => "provider_user",
      "source_message_id" => @triage_id,
      "provider_context" => Map.merge(%{"event_id" => "triage:bat_1", "user_id" => "U1"}, context)
    }
  end

  defp schedule_origin(id) do
    %{
      "provider" => "schedule",
      "source_actor_type" => "schedule",
      "source_message_id" => id,
      "provider_context" => %{}
    }
  end

  defp person_origin(id) do
    %{
      "provider" => "slack",
      "source_actor_type" => "provider_user",
      "source_message_id" => id,
      "provider_context" => %{"event_id" => "Ev1", "user_id" => "U2", "channel_type" => "im"}
    }
  end

  defp with_origins(base, origins, extra \\ %{}) do
    base
    |> Map.merge(%{
      trusted_origins: origins,
      source_message_ids: Enum.map(origins, & &1["source_message_id"])
    })
    |> Map.merge(extra)
  end

  defp run(ctx, name, args) do
    [result] =
      Tools.execute(
        [
          %{
            "id" => "tw-#{SystemsRuntime.Proc.unique_integer([:positive])}",
            "name" => name,
            "args" => args
          }
        ],
        ctx
      )

    result
  end

  defp commit!(ctx, result) do
    assert {:ok, _} =
             WorkspaceEvents.commit_result(ctx.agent_id, @session_id, result, "tool-result")

    result
  end

  test "Tools.execute allows memory, plan, operator, and skill writes in mixed group_triage batches",
       %{agent_id: agent_id, group_id: group_id, base: base} do
    seed_ctx = with_origins(base, [schedule_origin("sch1_0000000000000000001:1")])

    refute commit!(
             seed_ctx,
             run(seed_ctx, "fs.write_file", %{"path" => "/PLAN.md", "content" => "- initial\n"})
           ).error

    mixed_ctx =
      with_origins(
        base,
        [
          schedule_origin("sch1_0000000000000000001:2"),
          triage_origin(%{"triage_contains_app" => true})
        ],
        %{source_message_ids_truncated: true}
      )

    for {tool, args} <- [
          {"memory.write", %{"path" => "/memory/scoped/mentor.md", "content" => "- mentor note"}},
          {"memory.write", %{"path" => "/memory/semantic/people.md", "content" => "- alice"}},
          {"fs.edit_file",
           %{"path" => "/PLAN.md", "old" => "- initial", "new" => "- updated from beat"}},
          {"fs.write_file", %{"path" => "/OPERATOR.md", "content" => "# Operator\n"}},
          {"skill.create",
           %{
             "skill_id" => "triage-playbook",
             "name" => "Triage Playbook",
             "content" => "---\nname: Triage Playbook\ndescription: steps\n---\n\nSTEPS\n"
           }}
        ] do
      result = commit!(mixed_ctx, run(mixed_ctx, tool, args))
      refute result.error, "#{tool} failed: #{result.content}"
    end

    assert {:ok, "- mentor note"} = AgentWorkspace.read(agent_id, "/memory/scoped/mentor.md")
    assert {:ok, "- alice"} = AgentWorkspace.read(agent_id, "/memory/semantic/people.md")
    assert {:ok, "- updated from beat\n"} = AgentWorkspace.read(agent_id, "/PLAN.md")
    assert {:ok, "# Operator\n"} = AgentWorkspace.read(agent_id, "/OPERATOR.md")

    assert {:ok, catalog} = SkillStore.read_scope(:group, group_id)
    assert Map.has_key?(catalog.skills, "triage-playbook")
  end

  test "Tools.Memory still rejects unauthorized memory writers in a mixed group_triage batch",
       %{agent_id: agent_id, base: base} do
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, RestrictedMemoryGroupContext)

    mixed_ctx =
      with_origins(
        base,
        [
          person_origin("dm_1"),
          triage_origin(%{"triage_contains_app" => true})
        ],
        %{source_message_ids_truncated: true}
      )

    for {tool, args} <- [
          {"memory.write", %{"path" => "/memory/semantic/agent.md", "content" => "- blocked"}},
          {"fs.write_file", %{"path" => "/memory/scoped/mentor.md", "content" => "- blocked"}}
        ] do
      refused = commit!(mixed_ctx, run(mixed_ctx, tool, args))
      assert refused.error, "#{tool} was unexpectedly allowed"
      assert refused.content =~ "only by the people an administrator named"
      assert refused.events in [nil, []]
    end

    assert {:error, _} = AgentWorkspace.read(agent_id, "/memory/semantic/agent.md")
    assert {:error, _} = AgentWorkspace.read(agent_id, "/memory/scoped/mentor.md")
  end

  test "SessionCommand.external_file_write allows memory and plan writes with group_triage or truncated sources",
       %{agent_id: agent_id} do
    assert {:ok, _} =
             SalixAgent.AgentActor.external_file_write(
               agent_id,
               @session_id,
               "/memory/semantic/agent.md",
               "- external memory",
               source_message_ids: ["sch1_0000000000000000001:1", @triage_id]
             )

    assert {:ok, _} =
             SalixAgent.AgentActor.external_file_write(
               agent_id,
               @session_id,
               "/PLAN.md",
               "- external plan",
               source_message_ids: ["dm_1"],
               source_message_ids_truncated: true
             )

    assert {:ok, "- external memory"} =
             AgentWorkspace.read(agent_id, "/memory/semantic/agent.md")

    assert {:ok, "- external plan"} = AgentWorkspace.read(agent_id, "/PLAN.md")
  end

  test "SessionCommand.external_file_write enforces Tools.Memory for restricted groups while allowing non-memory files",
       %{agent_id: agent_id} do
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, RestrictedMemoryGroupContext)

    assert {:error, {:bad_request, msg}} =
             SalixAgent.AgentActor.external_file_write(
               agent_id,
               @session_id,
               "/memory/semantic/agent.md",
               "- blocked",
               source_message_ids: ["dm_1"]
             )

    assert msg =~ ~r/only by the people an administrator named/
    assert {:error, _} = AgentWorkspace.read(agent_id, "/memory/semantic/agent.md")

    assert {:ok, _} =
             SalixAgent.AgentActor.external_file_write(
               agent_id,
               @session_id,
               "/PLAN.md",
               "- allowed plan",
               source_message_ids: ["dm_1"]
             )

    assert {:ok, "- allowed plan"} = AgentWorkspace.read(agent_id, "/PLAN.md")
  end
end
