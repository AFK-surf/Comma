defmodule SalixAgent.SkillStoreCxoDreamingTest do
  @moduledoc """
  CXO Dreaming Skills in a Group's skill catalog
  (`SalixAgent.SkillCatalog.publish_cxo_dreaming/2` and
  `retract_cxo_dreaming/3`): a published skill never replaces another, and a
  retract removes only the skill that the same proposal published.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{SkillCatalog, SkillStore}
  alias SalixStore.S3

  @p1 "11111111-1111-4111-8111-111111111111"
  @p2 "22222222-2222-4222-8222-222222222222"

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)
    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, previous) end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    Process.put(:tenant_id, tenant_id)
    %{group_id: SalixStore.Ids.new_group_id(tenant_id), tenant_id: tenant_id}
  end

  defp publish(group_id, proposal_id, skill_id \\ "weekly-recap"),
    do:
      SkillCatalog.publish_cxo_dreaming(group_id, %{
        "proposal_id" => proposal_id,
        "tenant_id" => Process.get(:tenant_id),
        "skill_id" => skill_id,
        "name" => skill_id,
        "description" => "Weekly\nrecap",
        "body" => "Summarize the week."
      })

  defp skills(group_id) do
    {:ok, state} = SkillStore.read_scope(:group, group_id)
    state.skills
  end

  test "the Tenant comes from the Group id; another Tenant's id writes nothing", %{
    group_id: group_id
  } do
    attrs = %{
      "proposal_id" => @p1,
      "skill_id" => "weekly-recap",
      "name" => "weekly-recap",
      "description" => "Weekly recap",
      "body" => "Summarize the week."
    }

    other_tenant = SalixAgent.TestSupport.new_tenant_id()

    assert {:error, "tenant_id does not match the group"} =
             SkillCatalog.publish_cxo_dreaming(
               group_id,
               Map.put(attrs, "tenant_id", other_tenant)
             )

    refute Map.has_key?(skills(group_id), "weekly-recap")

    assert {:error, "group_id is invalid"} =
             SkillCatalog.publish_cxo_dreaming("grp_not_an_id", attrs)

    # Without a tenant_id the Group's own Tenant is used.
    assert {:ok, "distributed"} = SkillCatalog.publish_cxo_dreaming(group_id, attrs)
    assert skills(group_id)["weekly-recap"]["proposal_id"] == @p1
  end

  test "a retract removes only the skill its own proposal published", %{group_id: group_id} do
    assert {:ok, "distributed"} = publish(group_id, @p1)
    assert {:ok, "distributed"} = publish(group_id, @p1)

    assert %{"source" => "cxo_dreaming", "proposal_id" => @p1, "editable" => false} =
             skills(group_id)["weekly-recap"]

    # Another proposal neither replaces nor removes it.
    assert {:ok, "skipped_conflict"} = publish(group_id, @p2)
    assert {:ok, "revoked"} = SkillCatalog.retract_cxo_dreaming(group_id, "weekly-recap", @p2)
    assert skills(group_id)["weekly-recap"]["proposal_id"] == @p1

    assert {:ok, "revoked"} = SkillCatalog.retract_cxo_dreaming(group_id, "weekly-recap", @p1)
    refute Map.has_key?(skills(group_id), "weekly-recap")
  end

  test "an Agent's own skill of that id or name is never replaced or removed", %{
    group_id: group_id
  } do
    {:ok, event} =
      SkillStore.prepare_group_create(%{group_id: group_id, agent_id: "agt_owner"}, %{
        "skill_id" => "weekly-recap",
        "name" => "weekly-recap",
        "content" => "---\nname: weekly-recap\n---\nOur own."
      })

    {:ok, _} = SkillStore.commit_operation("own", %{}, [event])
    own = skills(group_id)["weekly-recap"]

    assert {:ok, "skipped_conflict"} = publish(group_id, @p1)
    assert {:ok, "revoked"} = SkillCatalog.retract_cxo_dreaming(group_id, "weekly-recap", @p1)
    assert skills(group_id)["weekly-recap"] == own
  end

  test "a built-in or Tenant skill of that id or name is not hidden", ctx do
    %{group_id: group_id, tenant_id: tenant_id} = ctx
    {:ok, builtin} = SalixAgent.BuiltinSkills.snapshot()
    builtin_id = builtin.skills |> Map.keys() |> Enum.sort() |> hd()

    assert {:ok, "skipped_conflict"} = publish(group_id, @p1, builtin_id)

    {:ok, event} =
      SkillStore.prepare_group_create(%{group_id: group_id, agent_id: "agt_admin"}, %{
        "skill_id" => "tenant-recap",
        "name" => "Weekly-Recap",
        "content" => "---\nname: Weekly-Recap\n---\nTenant text."
      })

    tenant_event = Map.put(event, "scope", %{"layer" => "tenant", "id" => tenant_id})
    {:ok, _} = SkillStore.commit_operation("tenant-skill", %{}, [tenant_event])

    assert {:ok, "skipped_conflict"} = publish(group_id, @p1)
    assert skills(group_id) == %{}
    {:ok, tenant} = SkillStore.read_scope(:tenant, tenant_id)
    assert %{"name" => "Weekly-Recap"} = tenant.skills["tenant-recap"]
  end

  test "the frontmatter holds only the name and description", %{group_id: group_id} do
    assert {:ok, "distributed"} = publish(group_id, @p1)
    %{"files" => %{"SKILL.md" => entry}} = skills(group_id)["weekly-recap"]
    {:ok, body} = SkillStore.read_entry("", entry)

    assert body ==
             "---\nname: weekly-recap\ndescription: Weekly recap\n---\n\nSummarize the week.\n"
  end
end
