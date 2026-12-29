defmodule SalixAgent.StandardSwarmSkillTest do
  @moduledoc """
  A built-in skill with `audience: standard_cft_swarm` (`team-proactive`) is
  in the skill index and runtime files of every Agent of a `"standard"` CFT
  Swarm, and in neither for any other Group. A non-built-in skill of the same
  id is never filtered.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.{BuiltinSkills, FileBackend, RoundConfig, SkillProjection, SkillStore}
  alias SalixStore.Ids

  @skill "team-proactive"
  @path "/.runtime/skills/team-proactive/SKILL.md"

  setup do
    previous_root = SystemsRuntime.get_env(:salix_agent, :builtin_skills_path)
    SystemsRuntime.delete_env(:salix_agent, :builtin_skills_path)
    SalixStore.S3.Fake.reset()
    SkillProjection.invalidate_cache()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if previous_root,
        do: SystemsRuntime.put_env(:salix_agent, :builtin_skills_path, previous_root)
    end)

    :ok
  end

  test "the shipped skill loads with a short prompt summary" do
    assert {:ok, %{skills: %{@skill => skill} = skills}} = BuiltinSkills.snapshot()
    assert skill["name"] == @skill
    assert skill["audience"] == "standard_cft_swarm"
    assert is_binary(skill["prompt_summary"]) and skill["prompt_summary"] != ""

    others =
      skills
      |> Map.delete(@skill)
      |> Map.values()
      |> Enum.reject(&(&1["activation"] == "per-message"))

    with_skill = SkillProjection.render_prompt_section(others ++ [skill])
    assert byte_size(with_skill) - byte_size(SkillProjection.render_prompt_section(others)) <= 159
  end

  test "another Group sees neither the index entry nor the file, but keeps its own skill of that id" do
    ctx = group_ctx(%{})

    assert {:ok, projection} = SkillProjection.materialize(ctx)
    refute @skill in Enum.map(projection.skills, & &1["skill_id"])
    assert {:ok, index} = SkillProjection.read(ctx, "/.runtime/skills/index.md")
    refute index =~ "skill_id: #{@skill}"
    assert {:error, :not_found} = FileBackend.read(ctx, @path)

    {:ok, event} =
      SkillStore.prepare_group_create(ctx, %{
        "skill_id" => @skill,
        "name" => @skill,
        "content" => "own skill"
      })

    assert {:ok, :created} = SkillStore.commit_operation("own-team-proactive", :created, [event])
    assert {:ok, "own skill", false} = FileBackend.read(ctx, @path)
  end

  test "the Router and a Worker of a standard CFT Swarm both see and read it" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "billing_owner" => %{"surface" => "bridge"}
    })

    for role <- ["router", "worker"] do
      %{"agent_id" => agent_id} =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{role: role})

      {:ok, config} = RoundConfig.build_runtime_session_config(agent_id, role, %{})
      assert @skill in Enum.map(config.miniskill_projection.skills, & &1["skill_id"])

      ctx = %{
        tenant_id: tenant_id,
        group_id: group_id,
        agent_id: agent_id,
        plugin_projection: config.plugin_projection,
        skill_projection_revision: config.skill_projection_revision
      }

      assert {:ok, body, false} = FileBackend.read(ctx, @path)
      assert body =~ "name: #{@skill}"

      # A cold `FileBackend.read`: no `skill_projection_revision`, no `standard_cft_swarm`.
      cold_ctx = Map.delete(ctx, :skill_projection_revision)
      assert {:ok, ^body, false} = FileBackend.read(cold_ctx, @path)
    end
  end

  test "the Worker of an outside chat of a standard Group is given no skill; an inside chat's is" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "billing_owner" => %{"surface" => "bridge"}
    })

    for external <- [true, false] do
      %{"agent_id" => agent_id} =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          role: "worker",
          purpose: SalixAgent.PrivacyCftPolicy.purpose()
        })

      {:ok, _scope} =
        SalixStore.PrivacyCftBindings.put_worker_scope(agent_id, %{
          "version" => 1,
          "agent_id" => agent_id,
          "group_id" => group_id,
          "provider" => "telegram",
          "connect_id" => "con_tg",
          "chat_id" => "-1001",
          "chat_type" => "group",
          "external" => external
        })

      {:ok, snapshot} = RoundConfig.build_round_snapshot(agent_id, %{})
      skills = Enum.map(snapshot.session_config.miniskill_projection.skills, & &1["skill_id"])

      # The organization's own skill set goes to no isolated chat.
      refute @skill in skills
      assert skills == [] == external
    end
  end

  test "a personal Group and an org-paid Collaborative Task Group get it nowhere" do
    collaboration = %{
      "purpose" => "collaboration",
      "hidden" => true,
      "billing_owner" => %{"surface" => "bridge"}
    }

    for attrs <- [%{}, collaboration], role <- ["router", "worker"] do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = Ids.new_group_id(tenant_id)
      SalixAgent.TestSupport.create_control_group!(group_id, attrs)

      %{"agent_id" => agent_id} =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{role: role})

      {:ok, config} = RoundConfig.build_runtime_session_config(agent_id, role, %{})
      refute @skill in Enum.map(config.miniskill_projection.skills, & &1["skill_id"])

      ctx = %{
        tenant_id: tenant_id,
        group_id: group_id,
        agent_id: agent_id,
        plugin_projection: config.plugin_projection
      }

      assert {:ok, index, false} = FileBackend.read(ctx, "/.runtime/skills/index.md")
      refute index =~ "skill_id: #{@skill}"
      assert {:error, :not_found} = FileBackend.read(ctx, @path)
    end
  end

  test "a warm round follows the Group becoming a standard CFT Swarm and back" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    %{"agent_id" => router} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router"
      })

    {:ok, cold} = RoundConfig.build_round_snapshot(router, %{})
    refute @skill in snapshot_skills(cold)

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "billing_owner" => %{"surface" => "bridge"}
    })

    {:ok, standard} = RoundConfig.refresh_round_snapshot(router, cold, %{})

    assert standard.session_config.skill_projection_revision !=
             cold.session_config.skill_projection_revision

    assert @skill in snapshot_skills(standard)

    SalixAgent.TestSupport.create_control_group!(group_id, %{"project_kind" => "privacy"})
    {:ok, privacy} = RoundConfig.refresh_round_snapshot(router, standard, %{})
    refute @skill in snapshot_skills(privacy)
  end

  test "an unbound group triage Worker of a standard CFT Swarm still sees no skill" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "billing_owner" => %{"surface" => "bridge"}
    })

    %{"agent_id" => agent_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker",
        purpose: SalixAgent.GroupTriagePolicy.purpose()
      })

    {:ok, config} =
      RoundConfig.build_runtime_session_config(agent_id, "worker", %{
        session_context: %{trusted_origins: []}
      })

    assert config.miniskill_projection.skills == []
  end

  test "the cache never serves one Swarm scope's projection to the other" do
    ctx = group_ctx(%{})

    assert {:ok, standard} = SkillProjection.materialize(Map.put(ctx, :standard_cft_swarm, true))
    assert @skill in Enum.map(standard.skills, & &1["skill_id"])

    other =
      ctx
      |> Map.put(:standard_cft_swarm, false)
      |> Map.put(:skill_projection_revision, standard.revision)

    assert {:ok, projection} = SkillProjection.materialize(other)
    refute @skill in Enum.map(projection.skills, & &1["skill_id"])
    assert {:error, :not_found} = SkillProjection.read(other, @path)

    keyed = Map.put(ctx, :skill_projection_revision, standard.revision)

    assert {:ok, {:cached, _}} =
             SkillProjection.prepare_materialization(Map.put(keyed, :standard_cft_swarm, true))

    assert {:ok, {:states, _}} =
             SkillProjection.prepare_materialization(Map.put(keyed, :standard_cft_swarm, false))
  end

  defp snapshot_skills(snapshot),
    do: Enum.map(snapshot.session_config.miniskill_projection.skills, & &1["skill_id"])

  defp group_ctx(attrs) do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, attrs)

    SalixAgent.TestSupport.with_plugin_projection(%{
      tenant_id: tenant_id,
      group_id: group_id,
      agent_id: Ids.new_agent_id(group_id)
    })
  end
end
