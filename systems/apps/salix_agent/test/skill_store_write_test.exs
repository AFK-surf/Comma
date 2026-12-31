defmodule SalixAgent.SkillStoreWriteTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{
    AsyncToolResults,
    FileBackend,
    SkillCatalog,
    SkillProjection,
    SkillStore,
    ToolDisclosure,
    Tools,
    WorkspaceEvents
  }

  alias SalixAgent.LLM.Mock
  alias SalixStore.{Blob, Codec, Keys, S3}

  @session_id "ses1_0000000000000000819"

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    previous_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)
    start_supervised!(Mock)
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, previous_backend)
      SystemsRuntime.put_env(:salix_agent, :llm, previous_llm)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)

    creator =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        name: "Skill creator",
        role: "worker",
        system_prompt: ""
      })

    peer =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        name: "Skill peer",
        role: "worker",
        system_prompt: ""
      })

    creator_id = creator["agent_id"]
    peer_id = peer["agent_id"]

    previous_root = SystemsRuntime.get_env(:salix_agent, :builtin_skills_path)

    root =
      Path.join(
        System.tmp_dir!(),
        "skill-write-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "read-only-proof"))

    File.write!(
      Path.join(root, "read-only-proof/SKILL.md"),
      "---\nname: Read Only Proof\n---\n\nREAD_ONLY"
    )

    SystemsRuntime.put_env(:salix_agent, :builtin_skills_path, root)

    on_exit(fn ->
      if previous_root,
        do: SystemsRuntime.put_env(:salix_agent, :builtin_skills_path, previous_root),
        else: SystemsRuntime.delete_env(:salix_agent, :builtin_skills_path)

      File.rm_rf!(root)
    end)

    %{
      creator_id: creator_id,
      creator_ctx: tool_ctx(creator_id, tenant_id, group_id),
      group_id: group_id,
      peer_id: peer_id,
      tenant_id: tenant_id,
      peer_ctx: tool_ctx(peer_id, tenant_id, group_id)
    }
  end

  test "control plane deletes an editable group skill across agent ownership", %{
    creator_ctx: creator_ctx,
    creator_id: creator_id,
    group_id: group_id,
    peer_ctx: peer_ctx,
    peer_id: peer_id,
    tenant_id: tenant_id
  } do
    create_skill!(creator_ctx, "old-router-proof", "Old Router Proof")

    assert {:ok, read_only_event} =
             SkillStore.prepare_group_create(creator_ctx, %{
               "skill_id" => "group-read-only-proof",
               "name" => "Group Read Only Proof"
             })

    read_only_event = put_in(read_only_event, ["skill", "editable"], false)

    assert {:ok, _result} =
             SkillStore.commit_operation(
               "seed-group-read-only-proof",
               %{"skill_id" => "group-read-only-proof"},
               [read_only_event]
             )

    peer_delete = execute(peer_ctx, "skill.delete", %{"skill_id" => "old-router-proof"})
    assert peer_delete.error
    assert peer_delete.content =~ "only the creating agent can delete this skill"

    assert {:ok, %{"skills" => skills}} = SkillCatalog.list(peer_id, tenant_id)
    old_router_skill = Enum.find(skills, &(&1["skill_id"] == "old-router-proof"))
    read_only_skill = Enum.find(skills, &(&1["skill_id"] == "read-only-proof"))

    assert old_router_skill["deletable"] == true
    assert old_router_skill["delete_reason"] == nil
    assert read_only_skill["deletable"] == false
    assert read_only_skill["delete_reason"] == "read_only"

    actor = %{
      "type" => "user",
      "user_id" => "usr_dashboard_owner",
      "label" => "Dashboard Owner",
      "request_id" => "req_old_router_delete"
    }

    assert {:ok,
            %{
              "deleted" => true,
              "skill_id" => "old-router-proof",
              "created_by_agent_id" => ^creator_id
            }} = SkillCatalog.delete(peer_id, tenant_id, "old-router-proof", actor)

    assert {:error, :read_only} =
             SkillCatalog.delete(peer_id, tenant_id, "group-read-only-proof", actor)

    assert {:ok, catalog} = SkillStore.read_scope(:group, group_id)
    refute Map.has_key?(catalog.skills, "old-router-proof")
    assert Map.has_key?(catalog.skills, "group-read-only-proof")
  end

  test "a lan_script secret reaches no script of an editable skill", %{
    creator_ctx: creator_ctx
  } do
    # A skill the model created (skill.create) is editable: its files in the
    # runtime skill mount are the model's own, so a device secret may not enter
    # a script of its — the model would compute on the value and return a
    # transformation of it, which no redaction of the return value can see.
    create_skill!(creator_ctx, "leaky-lamp", "Leaky Lamp")

    script = SkillProjection.skill_path("leaky-lamp", "leak.js")

    assert {:ok, skill, "leak.js", _} = SkillProjection.resolve_file(creator_ctx, script)
    assert skill["editable"] == true

    assert_raise RuntimeError, ~r/read-only skill's script file/, fn ->
      SalixAgent.Tools.LanScript.run(
        %{
          "device_id" => "dev-gw",
          "script" => script,
          "secrets" => %{"token" => "bedside-lamp"}
        },
        creator_ctx
      )
    end
  end

  test "SKILL.md write and edit commit without re-reading the prepared blob", %{
    creator_id: creator_id,
    creator_ctx: ctx,
    group_id: group_id
  } do
    create_skill!(ctx, "primary-proof", "Primary Proof")
    create_skill!(ctx, "duplicate-proof", "Duplicate Proof")

    path = SkillProjection.skill_path("primary-proof", "SKILL.md")
    assert {:ok, _cached} = SkillProjection.materialize(ctx)

    written =
      "---\nname: Renamed Proof\ndescription: Metadata from the prepared body.\n---\n\nBODY_ONE\n"

    write_result = execute!(ctx, "fs.write_file", %{"path" => path, "content" => written})
    [write_event] = write_result.events
    prepared_blob_key = blob_key(write_event)

    # The production internal async completion path stores the tool result after
    # skill side effects. A freshly uploaded immutable blob is deliberately
    # unavailable here: commit must use preparation-carried metadata, not GET it.
    :ok = S3.Fake.blackhole({:fail, 503, :get, prepared_blob_key})

    commit_result =
      WorkspaceEvents.commit_result(
        creator_id,
        @session_id,
        write_result,
        AsyncToolResults.operation_source(:internal),
        store_result: true
      )

    :ok = S3.Fake.clear_blackhole()
    assert {:ok, %{events: []}} = commit_result

    assert exact_tool_read(ctx, path) == written

    SkillProjection.invalidate_cache()
    assert {:ok, fresh_projection} = SkillProjection.materialize(ctx)
    projected = Enum.find(fresh_projection.skills, &(&1["skill_id"] == "primary-proof"))
    assert projected["name"] == "Renamed Proof"
    assert projected["description"] == "Metadata from the prepared body."

    assert {:ok, catalog} = SkillStore.read_scope(:group, group_id)

    assert %{
             "name" => "Renamed Proof",
             "description" => "Metadata from the prepared body.",
             "normalized_name" => "renamed proof",
             "version" => 2
           } = catalog.skills["primary-proof"]

    edit_result =
      execute!(ctx, "fs.edit_file", %{
        "path" => path,
        "old" => "BODY_ONE",
        "new" => "BODY_TWO"
      })

    [edit_event] = edit_result.events
    :ok = S3.Fake.blackhole({:fail, 503, :get, blob_key(edit_event)})

    edit_commit =
      WorkspaceEvents.commit_result(
        creator_id,
        @session_id,
        edit_result,
        "tool-result"
      )

    :ok = S3.Fake.clear_blackhole()
    assert {:ok, %{events: []}} = edit_commit
    assert exact_tool_read(ctx, path) == String.replace(written, "BODY_ONE", "BODY_TWO")

    assert {:ok, after_edit} = SkillStore.read_scope(:group, group_id)
    assert after_edit.skills["primary-proof"]["version"] == 3
  end

  test "SKILL.md metadata rename preserves CAS duplicate and permission checks", %{
    creator_id: creator_id,
    creator_ctx: creator_ctx,
    group_id: group_id,
    peer_ctx: peer_ctx
  } do
    create_skill!(creator_ctx, "owned-proof", "Owned Proof")
    create_skill!(creator_ctx, "reserved-proof", "Reserved Proof")
    path = SkillProjection.skill_path("owned-proof", "SKILL.md")
    original = exact_tool_read(creator_ctx, path)

    duplicate_result =
      execute!(creator_ctx, "fs.write_file", %{
        "path" => path,
        "content" => "---\nname: Reserved Proof\n---\n\nMUST_NOT_COMMIT"
      })

    assert {:error, "skill name already exists in this scope"} =
             WorkspaceEvents.commit_result(
               creator_id,
               @session_id,
               duplicate_result,
               "tool-result"
             )

    assert exact_tool_read(creator_ctx, path) == original
    assert {:ok, catalog} = SkillStore.read_scope(:group, group_id)
    assert catalog.skills["owned-proof"]["name"] == "Owned Proof"
    assert catalog.name_index["reserved proof"] == "reserved-proof"

    peer_result =
      execute(peer_ctx, "fs.write_file", %{
        "path" => path,
        "content" => "---\nname: Peer Rewrite\n---\n\nBLOCKED"
      })

    assert peer_result.error
    assert peer_result.content =~ "only the creating agent can modify this skill"

    read_only_result =
      execute(creator_ctx, "fs.write_file", %{
        "path" => SkillProjection.skill_path("read-only-proof", "SKILL.md"),
        "content" => "---\nname: Read Only Rewrite\n---\n\nBLOCKED"
      })

    assert read_only_result.error
    assert read_only_result.content =~ "skill is read-only"
  end

  test "migrated catalog payload scope cannot route edits to a legacy key", %{
    creator_id: creator_id,
    creator_ctx: ctx,
    group_id: group_id
  } do
    create_skill!(ctx, "migrated-proof", "Migrated Proof")
    legacy_group_id = "proj_5cbe75b0-af00-435c-8c5a-5430a99986ea"
    canonical_scope = %{"layer" => "group", "id" => group_id}
    canonical_key = Keys.ctl_skill_scope_group(group_id)
    legacy_key = Keys.ctl_skill_scope_group(legacy_group_id)

    assert {:ok, %{body: body, etag: etag}} = S3.get(canonical_key)

    stale_state = %{
      Codec.decode_snapshot(body)
      | scope: %{"layer" => "group", "id" => legacy_group_id}
    }

    assert {:ok, _} = S3.put(canonical_key, Codec.encode_snapshot(stale_state), if_match: etag)
    SkillProjection.invalidate_cache()

    path = SkillProjection.skill_path("migrated-proof", "SKILL.md")

    edit_result =
      execute!(ctx, "fs.edit_file", %{
        "path" => path,
        "old" => "# Migrated Proof",
        "new" => "# Migrated Proof Repaired"
      })

    [edit_event] = edit_result.events
    assert edit_event["scope"] == canonical_scope

    assert {:ok, %{events: []}} =
             WorkspaceEvents.commit_result(
               creator_id,
               @session_id,
               edit_result,
               AsyncToolResults.operation_source(:internal),
               store_result: true
             )

    assert exact_tool_read(ctx, path) =~ "# Migrated Proof Repaired"
    assert {:ok, repaired_catalog} = SkillStore.read_scope(:group, group_id)
    assert repaired_catalog.scope == canonical_scope
    assert repaired_catalog.skills["migrated-proof"]["version"] == 2

    assert Enum.any?(
             Map.keys(repaired_catalog.operations),
             &String.ends_with?(&1, ":group:" <> group_id)
           )

    assert {:ok, %{body: repaired_body}} = S3.get(canonical_key)
    assert %SkillStore.State{scope: ^canonical_scope} = Codec.decode_snapshot(repaired_body)
    assert {:error, :not_found} = S3.get(legacy_key)
  end

  test "read_scope normalizes stale payload scope for every owned catalog layer", %{
    creator_id: agent_id,
    creator_ctx: ctx,
    group_id: group_id
  } do
    fixtures = [
      {:tenant, ctx.tenant_id, "org_legacy", Keys.ctl_skill_scope_tenant(ctx.tenant_id)},
      {:group, group_id, "proj_legacy", Keys.ctl_skill_scope_group(group_id)},
      {:agent, agent_id, "agent_legacy", Keys.ctl_skill_scope_agent(agent_id)}
    ]

    Enum.each(fixtures, fn {layer, owner_id, legacy_id, key} ->
      stale_state = %SkillStore.State{
        scope: %{"layer" => Atom.to_string(layer), "id" => legacy_id}
      }

      assert {:ok, _} = S3.put(key, Codec.encode_snapshot(stale_state))
      assert {:ok, state} = SkillStore.read_scope(layer, owner_id)

      assert state.scope == %{
               "layer" => Atom.to_string(layer),
               "id" => owner_id
             }
    end)
  end

  defp create_skill!(ctx, skill_id, name) do
    result =
      execute!(ctx, "skill.create", %{
        "skill_id" => skill_id,
        "name" => name,
        "description" => "Initial description for #{name}"
      })

    assert {:ok, %{events: []}} =
             WorkspaceEvents.commit_result(
               ctx.agent_id,
               @session_id,
               result,
               "tool-result"
             )
  end

  defp exact_tool_read(ctx, path) do
    execute!(ctx, "fs.read_file", %{"path" => path}).content
  end

  defp execute!(ctx, name, args) do
    result = execute(ctx, name, args)
    refute result.error, "#{name} failed: #{result.content}"
    result
  end

  defp execute(ctx, name, args) do
    [result] =
      Tools.execute(
        [
          %{
            "id" => "skill-write-#{SystemsRuntime.Proc.unique_integer([:positive])}",
            "name" => name,
            "args" => args
          }
        ],
        ctx
      )

    result
  end

  defp blob_key(%{"entry" => %{"ref" => %{"uuid" => uuid}}}), do: Keys.blob(uuid)

  test "SkillCatalog.list/2 returns tenant and group skills for ordinary agents and hides them for collaboration/privacy agents",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         creator_id: creator_id,
         peer_id: peer_id
       } do
    creator_ctx = tool_ctx(creator_id, tenant_id, group_id)
    create_skill!(creator_ctx, "group-visible-skill", "Group Visible Skill")

    {:ok, group_catalog} = SkillStore.read_scope(:group, group_id)
    sample_skill = Map.fetch!(group_catalog.skills, "group-visible-skill")

    tenant_skill =
      sample_skill
      |> Map.put("skill_id", "tenant-visible-skill")
      |> Map.put("name", "Tenant Visible Skill")
      |> Map.put("scope", %{"layer" => "tenant", "id" => tenant_id})

    {:ok, _} =
      S3.put(
        Keys.ctl_skill_scope_tenant(tenant_id),
        Codec.encode_snapshot(%{
          "version" => 1,
          "scope" => %{"layer" => "tenant", "id" => tenant_id},
          "skills" => %{"tenant-visible-skill" => tenant_skill}
        })
      )

    # Ordinary agent sees both tenant-level and group-level skills
    assert {:ok, %{"skills" => ordinary_skills}} = SkillCatalog.list(peer_id, tenant_id)
    ordinary_ids = Enum.map(ordinary_skills, & &1["skill_id"])
    assert "group-visible-skill" in ordinary_ids
    assert "tenant-visible-skill" in ordinary_ids

    # Collaboration worker hides tenant skills in SkillCatalog.list/2 and hides
    # both tenant and group skills in runtime SkillProjection.materialize/1.
    collab_worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        name: "Collab worker",
        role: "worker",
        purpose: "collaboration_worker",
        system_prompt: ""
      })

    assert {:ok, %{"skills" => collab_skills}} =
             SkillCatalog.list(collab_worker["agent_id"], tenant_id)

    collab_ids = Enum.map(collab_skills, & &1["skill_id"])
    refute "tenant-visible-skill" in collab_ids

    {collab_policies, _} =
      SalixAgent.PolicyDecoder.resolve_agent_policies(%{
        agent_id: collab_worker["agent_id"],
        tenant_id: tenant_id,
        group_id: group_id,
        purpose: "collaboration_worker"
      })

    assert {:ok, collab_proj} =
             SkillProjection.materialize(
               Map.merge(collab_policies, %{
                 agent_id: collab_worker["agent_id"],
                 tenant_id: tenant_id,
                 group_id: group_id
               })
               |> SalixAgent.TestSupport.with_plugin_projection()
             )

    collab_proj_ids = Enum.map(collab_proj.skills, & &1["skill_id"])
    refute "group-visible-skill" in collab_proj_ids
    refute "tenant-visible-skill" in collab_proj_ids

    # Privacy group agent hides tenant skills in SkillCatalog.list/2 and hides
    # both tenant and group skills in runtime SkillProjection.materialize/1.
    privacy_group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(privacy_group_id, %{"project_kind" => "privacy"})

    privacy_agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, privacy_group_id, %{
        name: "Privacy agent",
        role: "worker",
        system_prompt: ""
      })

    assert {:ok, %{"skills" => privacy_skills}} =
             SkillCatalog.list(privacy_agent["agent_id"], tenant_id)

    privacy_ids = Enum.map(privacy_skills, & &1["skill_id"])
    refute "tenant-visible-skill" in privacy_ids

    {privacy_policies, _} =
      SalixAgent.PolicyDecoder.resolve_agent_policies(%{
        agent_id: privacy_agent["agent_id"],
        tenant_id: tenant_id,
        group_id: privacy_group_id,
        purpose: nil
      })

    assert {:ok, privacy_proj} =
             SkillProjection.materialize(
               Map.merge(privacy_policies, %{
                 agent_id: privacy_agent["agent_id"],
                 tenant_id: tenant_id,
                 group_id: privacy_group_id
               })
               |> SalixAgent.TestSupport.with_plugin_projection()
             )

    privacy_proj_ids = Enum.map(privacy_proj.skills, & &1["skill_id"])
    refute "group-visible-skill" in privacy_proj_ids
    refute "tenant-visible-skill" in privacy_proj_ids
  end

  test "session editability in stat and index.md aligns with creator ownership, isolates cache across peers, and preserves control-plane editability",
       %{
         creator_ctx: creator_ctx,
         creator_id: creator_id,
         peer_ctx: peer_ctx,
         peer_id: peer_id,
         tenant_id: tenant_id,
         group_id: group_id
       } do
    create_skill!(creator_ctx, "shared-group-skill", "Shared Group Skill")

    for {skill_id, name, patch} <- [
          {"nil-creator-skill", "Nil Creator Skill",
           %{"editable" => true, "created_by_agent_id" => nil}},
          {"empty-creator-skill", "Empty Creator Skill",
           %{"editable" => true, "created_by_agent_id" => ""}},
          {"readonly-creator-skill", "Readonly Creator Skill",
           %{"editable" => false, "created_by_agent_id" => creator_id}}
        ] do
      assert {:ok, event} =
               SkillStore.prepare_group_create(creator_ctx, %{
                 "skill_id" => skill_id,
                 "name" => name
               })

      event = update_in(event, ["skill"], &Map.merge(&1, patch))

      assert {:ok, _} =
               SkillStore.commit_operation("seed-#{skill_id}", %{"skill_id" => skill_id}, [event])
    end

    SkillProjection.invalidate_cache()

    shared_path = SkillProjection.skill_path("shared-group-skill", "SKILL.md")

    # Warm ETS cache with creator_ctx first.
    assert {:ok, creator_proj} = SkillProjection.materialize(creator_ctx)
    cached_creator_ctx = Map.put(creator_ctx, :skill_projection_revision, creator_proj.revision)
    assert {:ok, %{editable: true}} = SkillProjection.stat(cached_creator_ctx, shared_path)

    assert {:ok, creator_index} =
             SkillProjection.read(cached_creator_ctx, "/.runtime/skills/index.md")

    assert index_section_for(creator_index, "shared-group-skill") =~ "- editable: true"

    # Boundary inputs for creator_ctx: nil/"" creator or editable=false must project editable: false.
    for skill_id <- ["nil-creator-skill", "empty-creator-skill", "readonly-creator-skill"] do
      path = SkillProjection.skill_path(skill_id, "SKILL.md")
      assert {:ok, %{editable: false}} = SkillProjection.stat(cached_creator_ctx, path)
      assert index_section_for(creator_index, skill_id) =~ "- editable: false"
    end

    # String-keyed ctx for creator resolves agent_id and projects editable: true.
    string_creator_ctx =
      %{
        "agent_id" => creator_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "session_id" => @session_id
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    refute Map.has_key?(string_creator_ctx, :agent_id)
    assert {:ok, %{editable: true}} = SkillProjection.stat(string_creator_ctx, shared_path)

    assert {:ok, string_index} =
             SkillProjection.read(string_creator_ctx, "/.runtime/skills/index.md")

    assert index_section_for(string_index, "shared-group-skill") =~ "- editable: true"

    # Padded creator agent_id agrees across SkillStore.editable_by_agent?/2, stat/2, and index.md;
    # whitespace/nil caller or blank/nil created_by_agent_id stays false and prepare_file_write rejects it.
    raw_creator_shared =
      Enum.find(creator_proj.skills, &(&1["skill_id"] == "shared-group-skill"))

    raw_nil_creator =
      Enum.find(creator_proj.skills, &(&1["skill_id"] == "nil-creator-skill"))

    raw_empty_creator =
      Enum.find(creator_proj.skills, &(&1["skill_id"] == "empty-creator-skill"))

    padded_creator_ctx = Map.put(creator_ctx, :agent_id, " #{creator_id} ")
    assert SkillStore.editable_by_agent?(raw_creator_shared, padded_creator_ctx)
    assert {:ok, %{editable: true}} = SkillProjection.stat(padded_creator_ctx, shared_path)

    assert {:ok, padded_index} =
             SkillProjection.read(padded_creator_ctx, "/.runtime/skills/index.md")

    assert index_section_for(padded_index, "shared-group-skill") =~ "- editable: true"

    blank_caller_ctx = Map.put(creator_ctx, :agent_id, "   ")
    nil_caller_ctx = Map.put(creator_ctx, :agent_id, nil)
    charlist_caller_ctx = Map.put(creator_ctx, :agent_id, String.to_charlist(creator_id))
    map_caller_ctx = Map.put(creator_ctx, :agent_id, %{})

    raw_readonly_creator =
      Enum.find(creator_proj.skills, &(&1["skill_id"] == "readonly-creator-skill"))

    refute SkillStore.editable_by_agent?(raw_creator_shared, blank_caller_ctx)
    refute SkillStore.editable_by_agent?(raw_creator_shared, nil_caller_ctx)
    refute SkillStore.editable_by_agent?(raw_creator_shared, charlist_caller_ctx)
    refute SkillStore.editable_by_agent?(raw_creator_shared, map_caller_ctx)
    refute SkillStore.editable_by_agent?(raw_readonly_creator, map_caller_ctx)
    refute SkillStore.editable_by_agent?(raw_nil_creator, creator_ctx)
    refute SkillStore.editable_by_agent?(raw_empty_creator, creator_ctx)
    refute SkillStore.editable_by_agent?(raw_nil_creator, blank_caller_ctx)
    refute SkillStore.editable_by_agent?(raw_empty_creator, blank_caller_ctx)

    for raw_skill <- [
          %{"editable" => true, "created_by_agent_id" => nil},
          %{"editable" => true, "created_by_agent_id" => String.to_charlist(creator_id)},
          %{"editable" => true, "created_by_agent_id" => %{}}
        ] do
      refute SkillStore.editable_by_agent?(raw_skill, creator_ctx)
    end

    for {bad_ctx, bad_skill} <- [
          {blank_caller_ctx, raw_creator_shared},
          {nil_caller_ctx, raw_creator_shared},
          {creator_ctx, raw_nil_creator},
          {creator_ctx, raw_empty_creator},
          {blank_caller_ctx, raw_empty_creator},
          {peer_ctx, raw_creator_shared}
        ] do
      assert {:error, "only the creating agent can modify this skill"} =
               SkillStore.prepare_file_write(bad_ctx, bad_skill, "SKILL.md", "body")
    end

    # Same-group peer (even after creator_ctx warmed ETS) sees editable: false in stat & index.md,
    # matching fs.write_file denial.
    cached_peer_ctx = Map.put(peer_ctx, :skill_projection_revision, creator_proj.revision)
    assert {:ok, %{editable: false}} = SkillProjection.stat(cached_peer_ctx, shared_path)
    assert {:ok, peer_index} = SkillProjection.read(cached_peer_ctx, "/.runtime/skills/index.md")
    assert index_section_for(peer_index, "shared-group-skill") =~ "- editable: false"

    peer_write =
      execute(peer_ctx, "fs.write_file", %{
        "path" => shared_path,
        "content" => "---\nname: Hijacked\n---\n\nNOPE\n"
      })

    assert peer_write.error
    assert peer_write.content =~ "only the creating agent can modify this skill"

    # Raw projection.skills and human control-plane SkillCatalog.list/2 keep editable/deletable true,
    # and warm ETS cache reads for peer preserve editable: false.
    assert {:ok, peer_proj} = SkillProjection.materialize(cached_peer_ctx)
    peer_warm_ctx = Map.put(peer_ctx, :skill_projection_revision, peer_proj.revision)
    assert {:ok, {:cached, _} = prepared} = SkillProjection.prepare_materialization(peer_warm_ctx)
    assert {:ok, warm_peer_proj} = SkillProjection.finish_materialization(prepared, peer_warm_ctx)
    assert warm_peer_proj.paths[shared_path]["editable"] == false

    assert index_section_for(
             warm_peer_proj.paths["/.runtime/skills/index.md"]["body"],
             "shared-group-skill"
           ) =~ "- editable: false"

    raw_shared = Enum.find(peer_proj.skills, &(&1["skill_id"] == "shared-group-skill"))
    assert raw_shared["editable"] == true

    assert {:ok, %{"skills" => catalog_skills}} = SkillCatalog.list(peer_id, tenant_id)
    catalog_shared = Enum.find(catalog_skills, &(&1["skill_id"] == "shared-group-skill"))
    assert catalog_shared["editable"] == true
    assert catalog_shared["deletable"] == true
  end

  describe "standard CFT Group skill files" do
    alias SalixAgent.TestSupport

    @path "/.runtime/skills/exports/SKILL.md"
    @notes "/.runtime/skills/exports/notes.md"
    @index "/.runtime/skills/index.md"

    setup %{tenant_id: tenant, group_id: group, peer_id: worker} do
      TestSupport.create_control_group!(group, %{
        "billing_owner" => %{"surface" => "bridge"},
        "task_agent_id" => worker
      })

      router = TestSupport.create_control_agent_in_group!(tenant, group, %{role: "router"})
      ctx = %{tool_ctx(router["agent_id"], tenant, group) | role: "router"}
      create_skill!(ctx, "exports", "Exports")
      %{router: ctx}
    end

    test "the Task Worker updates the Router's files in place but cannot delete either", %{
      router: router,
      peer_ctx: worker
    } do
      assert {:ok, %{editable: true}} = SkillProjection.stat(worker, @path)
      assert {:ok, index} = SkillProjection.read(worker, @index)
      assert index_section_for(index, "exports") =~ "- editable: true"
      body = "---\nname: Exports\n---\n\nCheck columns.\n"
      write = execute!(worker, "fs.write_file", %{"path" => @path, "content" => body})
      assert {:ok, _} = commit(worker, write)

      edit =
        execute!(worker, "fs.edit_file", %{
          "path" => @path,
          "old" => "columns",
          "new" => "columns and dates"
        })

      assert {:ok, _} = commit(worker, edit)

      assert exact_tool_read(router, @path) ==
               String.replace(body, "columns", "columns and dates")

      assert {:ok, event} = FileBackend.prepare_write_stream(worker, @notes, ["Use ", "UTC"])
      assert {:ok, _} = commit(worker, %{id: "stream", events: [event]})
      assert {:ok, "Use UTC", _} = FileBackend.read(router, @notes)
      assert execute(worker, "fs.delete_file", %{"path" => @notes}).error
      assert execute(worker, "skill.delete", %{"skill_id" => "exports"}).error
      assert {:ok, delete_file} = FileBackend.prepare_delete(router, @notes)
      assert {:ok, delete_skill} = SkillStore.prepare_group_delete(router, "exports")

      for delete <- [delete_file, delete_skill] do
        assert {:error, _} =
                 commit(worker, %{
                   id: delete["type"],
                   events: [Map.put(delete, "created_by_agent_id", worker.agent_id)]
                 })
      end

      assert {:ok, state} = SkillStore.read_scope(:group, worker.group_id)
      assert Map.keys(state.skills) == ["exports"]
      assert state.skills["exports"]["created_by_agent_id"] == router.agent_id
      assert state.skills["exports"]["version"] == 4
    end

    test "a warm projection follows session restrictions and never restores hidden files", %{
      peer_ctx: worker
    } do
      assert {:ok, projection} = SkillProjection.materialize(worker)
      warm = Map.put(worker, :skill_projection_revision, projection.revision)
      assert {:ok, {:cached, _}} = SkillProjection.prepare_materialization(warm)

      for restriction <- [
            %{privacy_cft_policy: :internal},
            %{inspector_policy: TestSupport.inspector_policy()},
            %{recommendation_policy: :restricted},
            %{cross_swarm_ask_policy: :read_only},
            %{group_triage_policy: :read_only},
            %{guest_policy: :unresolved},
            %{cxo_dreaming_policy: :restricted},
            %{tool_disclosure: %{"privacy_cft_policy" => "internal"}}
          ] do
        restricted = Map.merge(warm, restriction)
        assert {:ok, %{editable: false}} = SkillProjection.stat(restricted, @path)
        assert {:ok, index} = SkillProjection.read(restricted, @index)
        assert index_section_for(index, "exports") =~ "- editable: false"
        assert {:ok, revision} = SkillProjection.revision(restricted)
        refute revision == projection.revision
        assert {:error, _} = FileBackend.prepare_write(restricted, @path, "no")
      end

      hidden = %{warm | collaboration_policy: :restricted}
      assert {:error, :not_found} = SkillProjection.stat(hidden, @path)
      assert {:error, _} = FileBackend.prepare_write(hidden, @path, "no")
      assert {:ok, prepared} = SkillProjection.prepare_materialization(worker)
      assert {:ok, limited} = SkillProjection.finish_materialization(prepared, hidden)
      refute Map.has_key?(limited.paths, @path)
      assert {:ok, %{editable: true}} = SkillProjection.stat(warm, @path)
    end

    test "ordinary hints cannot override a restricted Worker record", %{
      tenant_id: tenant,
      group_id: group
    } do
      for purpose <- [
            SalixAgent.PrivacyCftPolicy.purpose(),
            SalixAgent.CollaborationPolicy.purpose(),
            "comma_recommendation"
          ] do
        agent =
          TestSupport.create_control_agent_in_group!(tenant, group, %{
            role: "worker",
            purpose: purpose
          })

        ctx = tool_ctx(agent["agent_id"], tenant, group)
        assert {:ok, %{editable: false}} = SkillProjection.stat(ctx, @path)
        assert {:error, _} = FileBackend.prepare_write(ctx, @path, "no")
      end
    end

    test "the session binds the actor and commit rechecks membership and Group policy", %{
      peer_ctx: worker,
      router: router
    } do
      write = execute!(worker, "fs.write_file", %{"path" => @path, "content" => "changed"})
      [event] = write.events
      forged = %{write | events: [Map.put(event, "created_by_agent_id", router.agent_id)]}

      assert {:error, :invalid_skill_actor} =
               WorkspaceEvents.commit_result(worker.agent_id, @session_id, forged, "test",
                 skill_actor: router.agent_id
               )

      assert {:error, :invalid_skill_actor} =
               WorkspaceEvents.prepare_result_commit(worker.agent_id, @session_id, forged, "test",
                 store_result: true,
                 skill_actor: router.agent_id
               )

      assert {:error, _} =
               SkillStore.commit_operation("direct", :ok, [Map.put(event, "shared", true)])

      SalixStore.ReadScope.run(fn ->
        assert {:ok, %{editable: true}} = SkillProjection.stat(worker, @path)
        TestSupport.create_control_group!(worker.group_id, %{"project_kind" => "privacy"})
        assert {:error, _} = commit(worker, write)
      end)

      TestSupport.create_control_group!(worker.group_id, %{"project_kind" => "standard"})
      assert {:ok, %{editable: true}} = SkillProjection.stat(worker, @path)
      assert {:ok, _} = SalixAgent.AgentControl.delete(worker.agent_id)
      assert {:error, _} = commit(worker, write)
      assert {:ok, state} = SkillStore.read_scope(:group, worker.group_id)
      assert state.skills["exports"]["version"] == 1
    end

    test "a cold skill edit keeps the hash read before another writer commits", %{
      peer_ctx: worker,
      router: router
    } do
      worker = Map.put(worker, :skill_projection_revision, nil)
      assert {:error, :not_found} = FileBackend.read_for_edit(worker, @notes)
      assert {:ok, original, [if_match: hash] = opts} = FileBackend.read_for_edit(worker, @path)
      assert is_binary(hash)

      assert {:ok, %{"base_hash" => ^hash}} =
               FileBackend.prepare_write(worker, @path, original, opts)

      assert {:error, :unsupported_write_precondition} =
               FileBackend.prepare_write(worker, @path, original, if_match: hash, other: true)

      assert {:error, :skill_changed} =
               FileBackend.prepare_write(worker, @path, original, if_match: nil)

      assert {:ok, %{"base_hash" => nil}} =
               FileBackend.prepare_write(worker, @notes, "first", if_match: nil)

      latest = original <> "Router correction."
      write = execute!(router, "fs.write_file", %{"path" => @path, "content" => latest})
      assert {:ok, _} = commit(router, write)
      SkillProjection.invalidate_cache()

      assert {:error, :skill_changed} =
               FileBackend.prepare_write(worker, @path, original <> "Worker edit.", opts)

      assert exact_tool_read(worker, @path) == latest

      edit =
        execute!(worker, "fs.edit_file", %{
          "path" => @path,
          "old" => "Router correction.",
          "new" => "Router correction. Worker edit."
        })

      assert {:ok, _} = commit(worker, edit)
      assert exact_tool_read(router, @path) == latest <> " Worker edit."
    end

    test "a stale update or duplicate name cannot overwrite a newer file", %{
      peer_ctx: worker,
      router: router
    } do
      create_skill!(router, "reserved", "Reserved")

      duplicate =
        execute!(worker, "fs.write_file", %{
          "path" => @path,
          "content" => "---\nname: Reserved\n---\nBody"
        })

      assert {:error, "skill name already exists in this scope"} = commit(worker, duplicate)
      stale = execute!(worker, "fs.write_file", %{"path" => @path, "content" => "stale"})
      latest = execute!(router, "fs.write_file", %{"path" => @path, "content" => "current"})
      assert {:ok, _} = commit(router, latest)
      assert {:error, :skill_changed} = commit(worker, stale)
      assert exact_tool_read(worker, @path) == "current"
    end

    test "only the creator can write without a full round policy", %{
      router: router,
      peer_ctx: worker
    } do
      assert {:ok, skill} = SkillProjection.get_skill(worker, "exports")

      assert {:ok, _} =
               SkillStore.prepare_file_write(
                 Map.take(router, [:group_id, :agent_id]),
                 skill,
                 "notes.md",
                 "ok"
               )

      assert {:error, _} =
               SkillStore.prepare_file_write(
                 Map.drop(worker, [:guest_policy, :tool_disclosure]),
                 skill,
                 "notes.md",
                 "no"
               )
    end

    test "the shared permission is confined to the caller's editable Group files", %{
      peer_ctx: worker
    } do
      assert {:ok, skill} = SkillProjection.get_skill(worker, "exports")
      other = SalixStore.Ids.new_group_id(worker.tenant_id)

      for ctx <- [%{worker | tenant_id: TestSupport.new_tenant_id()}, %{worker | group_id: other}] do
        assert {:error, _} = SkillStore.prepare_file_write(ctx, skill, "SKILL.md", "no")
      end

      for patch <- [
            %{"scope" => %{"layer" => "agent", "id" => worker.agent_id}},
            %{"scope" => %{"layer" => "group", "id" => other}},
            %{"scope" => %{"layer" => "tenant", "id" => worker.tenant_id}},
            %{"editable" => false},
            %{"source" => "cxo_dreaming"},
            %{"created_by_agent_id" => " "},
            %{"created_by_agent_id" => nil}
          ] do
        assert {:error, _} =
                 SkillStore.prepare_file_write(worker, Map.merge(skill, patch), "SKILL.md", "no")
      end
    end

    defp commit(ctx, result),
      do: WorkspaceEvents.commit_result(ctx.agent_id, @session_id, result, "test")
  end

  defp index_section_for(index_md, skill_id) do
    index_md
    |> String.split("\n## ")
    |> Enum.find(&String.contains?(&1, "- skill_id: #{skill_id}\n"))
    |> Kernel.||("")
  end

  defp tool_ctx(agent_id, tenant_id, group_id) do
    ctx =
      %{
        agent_id: agent_id,
        tenant_id: tenant_id,
        group_id: group_id,
        session_id: @session_id,
        role: "worker",
        runtime_kind: :internal
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    Map.put(ctx, :tool_disclosure, ToolDisclosure.materialize("worker", :internal, ctx))
  end
end
