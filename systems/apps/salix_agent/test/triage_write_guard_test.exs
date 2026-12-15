defmodule SalixAgent.TriageWriteGuardTest do
  @moduledoc """
  A turn that group triage started writes no memory or skill, and, when its
  batch holds an app's message, no `/PLAN.md` or `/OPERATOR.md`
  (`SalixAgent.TriageWriteGuard`), whichever tool makes the write. Driven
  through `Tools.execute/2` and the round's commit (`WorkspaceEvents`), then
  read back.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentWorkspace, SkillProjection, SkillStore, ToolDisclosure, Tools}
  alias SalixAgent.WorkspaceEvents
  alias SalixStore.S3

  @session_id "ses1_0000000000000000927"

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    previous_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, previous_backend)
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

  @triage_id "im_provider:slack:imc_1:triage:bat_1"

  defp triage_origin(context) do
    %{
      "provider" => "slack",
      "source_actor_type" => "provider_user",
      "source_message_id" => @triage_id,
      "provider_context" => Map.merge(%{"event_id" => "triage:bat_1", "user_id" => "U1"}, context)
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

  # People only; an app's message somewhere in the batch; a batch from a
  # node that does not say; and a call narrowed to a person's message of an
  # activation that also holds the triage batch.
  defp people_triage(base),
    do: with_origins(base, [triage_origin(%{"triage_contains_app" => false})])

  defp app_triages(base) do
    [
      with_origins(base, [triage_origin(%{"triage_contains_app" => true})]),
      with_origins(base, [
        triage_origin(%{"triage_contains_app" => false, "app_authored" => true})
      ]),
      with_origins(base, [triage_origin(%{})]),
      with_origins(base, [person_origin("dm_1")], %{
        activation_source_message_ids: ["dm_1", @triage_id]
      })
    ]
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

  # What the round commits after the call.
  defp commit!(ctx, result) do
    assert {:ok, _} =
             WorkspaceEvents.commit_result(ctx.agent_id, @session_id, result, "tool-result")

    result
  end

  defp skill_ids(group_id) do
    {:ok, catalog} = SkillStore.read_scope(:group, group_id)
    Map.keys(catalog.skills)
  end

  defp seed_skill!(ctx, skill_id) do
    result =
      run(ctx, "skill.create", %{
        "skill_id" => skill_id,
        "name" => skill_id,
        "content" => "---\nname: #{skill_id}\ndescription: seed\n---\n\nSEED\n"
      })

    refute result.error, result.content
    commit!(ctx, result)
  end

  test "a triage turn changes no memory and no skill, whatever tool it uses",
       %{agent_id: agent_id, group_id: group_id, base: base} do
    trusted = with_origins(base, [person_origin("dm_0")])
    seed_skill!(trusted, "seeded")

    commit!(
      trusted,
      run(trusted, "memory.write", %{
        "path" => "/memory/semantic/people.md",
        "content" => "- seed"
      })
    )

    skill_path = SkillProjection.skill_path("seeded", "SKILL.md")

    for ctx <- [people_triage(base) | app_triages(base)] do
      for {tool, args} <- [
            {"skill.create",
             %{
               "skill_id" => "playbook",
               "name" => "Playbook",
               "content" => "---\nname: Playbook\ndescription: x\n---\n\nX\n"
             }},
            {"skill.copy",
             %{"source_skill_id" => "seeded", "skill_id" => "copied", "name" => "Copied"}},
            {"skill.delete", %{"skill_id" => "seeded"}},
            {"fs.edit_file", %{"path" => skill_path, "old" => "SEED", "new" => "CHANGED"}},
            {"memory.write", %{"path" => "/memory/semantic/people.md", "content" => "- changed"}},
            {"fs.write_file", %{"path" => "/memory/semantic/agent.md", "content" => "- changed"}}
          ] do
        refused = commit!(ctx, run(ctx, tool, args))
        assert refused.error, "#{tool} was allowed"
        assert refused.content =~ "group triage started", "#{tool}: #{refused.content}"
        assert refused.events in [nil, []]
      end
    end

    assert skill_ids(group_id) == ["seeded"]
    SkillProjection.invalidate_cache()
    assert {:ok, projection} = SkillProjection.materialize(trusted)
    assert Enum.map(projection.skills, & &1["skill_id"]) |> Enum.member?("seeded")
    refute Enum.any?(projection.skills, &(&1["skill_id"] in ["playbook", "copied"]))
    assert {:ok, "- seed"} = AgentWorkspace.read(agent_id, "/memory/semantic/people.md")
    assert {:error, _} = AgentWorkspace.read(agent_id, "/memory/semantic/agent.md")

    # Reads and other files stay open to it.
    ctx = people_triage(base)
    refute run(ctx, "memory.get", %{"path" => "/memory/semantic/people.md"}).error

    refute commit!(ctx, run(ctx, "fs.write_file", %{"path" => "/notes.md", "content" => "n"})).error
  end

  test "a triage batch with an app's message cannot write the plan or the profile; one of people can note the plan",
       %{agent_id: agent_id, base: base} do
    for ctx <- app_triages(base), path <- ["/PLAN.md", "/OPERATOR.md"] do
      refused =
        commit!(ctx, run(ctx, "fs.write_file", %{"path" => path, "content" => "injected"}))

      assert refused.error, "#{path} was written"
      assert refused.content =~ "group triage started"
      assert refused.events in [nil, []]
    end

    assert {:error, _} = AgentWorkspace.read(agent_id, "/PLAN.md")
    assert {:error, _} = AgentWorkspace.read(agent_id, "/OPERATOR.md")

    ctx = people_triage(base)

    refute commit!(
             ctx,
             run(ctx, "fs.write_file", %{"path" => "/PLAN.md", "content" => "- noted"})
           ).error

    assert {:ok, "- noted"} = AgentWorkspace.read(agent_id, "/PLAN.md")
  end

  test "copy, move and delete reach no guarded file through an unresolved path",
       %{agent_id: agent_id, base: base} do
    trusted = with_origins(base, [person_origin("dm_0")])

    for {path, body} <- [
          {"/PLAN.md", "plan"},
          {"/OPERATOR.md", "profile"},
          {"/notes.md", "notes"}
        ],
        do:
          refute(
            commit!(trusted, run(trusted, "fs.write_file", %{"path" => path, "content" => body})).error
          )

    commit!(
      trusted,
      run(trusted, "memory.write", %{
        "path" => "/memory/semantic/people.md",
        "content" => "- seed"
      })
    )

    [ctx | _] = app_triages(base)

    for {tool, args} <- [
          {"fs.delete_file", %{"path" => "/./PLAN.md"}},
          {"fs.delete_file", %{"path" => "//OPERATOR.md"}},
          {"fs.delete_file", %{"path" => "/a/../memory/semantic/people.md"}},
          {"fs.copy_file", %{"from" => "/notes.md", "to" => "/a/../PLAN.md"}},
          {"fs.copy_file", %{"from" => "/notes.md", "to" => "/./memory/semantic/agent.md"}},
          {"fs.copy_file", %{"from" => "/notes.md", "to" => "//memory//semantic/agent.md"}},
          {"fs.move_file", %{"from" => "/a/../memory/semantic/people.md", "to" => "/old.md"}},
          {"fs.move_file", %{"from" => "/notes.md", "to" => "//PLAN.md"}}
        ] do
      refused = commit!(ctx, run(ctx, tool, args))
      assert refused.error, "#{tool} #{inspect(args)} was allowed"
      assert refused.events in [nil, []], "#{tool} #{inspect(args)}"
    end

    assert {:ok, "plan"} = AgentWorkspace.read(agent_id, "/PLAN.md")
    assert {:ok, "profile"} = AgentWorkspace.read(agent_id, "/OPERATOR.md")
    assert {:ok, "notes"} = AgentWorkspace.read(agent_id, "/notes.md")
    assert {:ok, "- seed"} = AgentWorkspace.read(agent_id, "/memory/semantic/people.md")
    assert {:error, _} = AgentWorkspace.read(agent_id, "/memory/semantic/agent.md")
    assert {:error, _} = AgentWorkspace.read(agent_id, "/old.md")
  end

  test "a call whose source ids were cut short writes nothing guarded",
       %{agent_id: agent_id, base: base} do
    ctx = with_origins(base, [person_origin("dm_1")], %{source_message_ids_truncated: true})

    for {tool, args} <- [
          {"memory.write", %{"path" => "/memory/semantic/people.md", "content" => "- x"}},
          {"fs.write_file", %{"path" => "/PLAN.md", "content" => "x"}},
          {"fs.write_file", %{"path" => "/OPERATOR.md", "content" => "x"}}
        ] do
      refused = commit!(ctx, run(ctx, tool, args))
      assert refused.error, "#{tool} was allowed"
      assert refused.content =~ "group triage started"
    end

    assert {:error, _} = AgentWorkspace.read(agent_id, "/PLAN.md")
  end

  test "a call narrowed to a person's message of an activation that also holds a triage batch writes nothing guarded",
       %{agent_id: agent_id, base: base} do
    ctx =
      with_origins(base, [
        triage_origin(%{"triage_contains_app" => false, "user_id" => "U1"}),
        person_origin("dm_1")
      ])

    for {tool, args} <- [
          {"memory.write", %{"path" => "/memory/semantic/people.md", "content" => "- x"}},
          {"fs.write_file", %{"path" => "/PLAN.md", "content" => "x"}}
        ] do
      # The envelope names the person: `ToolCallProvenance` narrows the call
      # to that message alone.
      [refused] =
        Tools.execute(
          [
            %{
              "id" => "tw-#{SystemsRuntime.Proc.unique_integer([:positive])}",
              "name" => tool,
              "args" => args,
              "acting_source_message_id" => "dm_1"
            }
          ],
          ctx
        )

      commit!(ctx, refused)
      assert refused.error, "#{tool} was allowed"
      assert refused.content =~ "group triage started"
    end

    assert {:error, _} = AgentWorkspace.read(agent_id, "/PLAN.md")
  end

  test "a CMFT file write of a triage turn writes nothing guarded", %{agent_id: agent_id} do
    triage_id = "im_provider:slack:imc_1:triage:bat_1"

    for path <- ["/PLAN.md", "/memory/semantic/agent.md", "/.runtime/skills/x/SKILL.md"] do
      assert {:error, {:bad_request, message}} =
               SalixAgent.AgentActor.external_file_write(agent_id, @session_id, path, "x",
                 source_message_ids: [triage_id]
               )

      assert message =~ "group triage started"
    end

    assert {:error, {:bad_request, message}} =
             SalixAgent.AgentActor.external_file_write(agent_id, @session_id, "/PLAN.md", "x",
               source_message_ids: ["dm_1"],
               source_message_ids_truncated: true
             )

    assert message =~ "group triage started"
    assert {:error, _} = AgentWorkspace.read(agent_id, "/PLAN.md")
    assert {:error, _} = AgentWorkspace.read(agent_id, "/memory/semantic/agent.md")
  end

  test "a person's message or a scheduled run still saves a playbook and edits it",
       %{group_id: group_id, base: base} do
    schedule = %{
      "provider" => "schedule",
      "source_actor_type" => "schedule",
      "source_message_id" => "sch1_0000000000000000001:1",
      "provider_context" => %{}
    }

    for {ctx, id} <- [
          {with_origins(base, [person_origin("dm_9")]), "from-person"},
          {with_origins(base, [schedule]), "from-schedule"}
        ] do
      seed_skill!(ctx, id)
      path = SkillProjection.skill_path(id, "SKILL.md")
      SkillProjection.invalidate_cache()

      edit =
        commit!(
          ctx,
          run(ctx, "fs.edit_file", %{"path" => path, "old" => "SEED", "new" => "STEPS"})
        )

      refute edit.error, edit.content
      SkillProjection.invalidate_cache()
      assert {:ok, projection} = SkillProjection.materialize(ctx)
      assert Enum.any?(projection.skills, &(&1["skill_id"] == id))
    end

    assert Enum.sort(skill_ids(group_id)) == ["from-person", "from-schedule"]
  end
end
