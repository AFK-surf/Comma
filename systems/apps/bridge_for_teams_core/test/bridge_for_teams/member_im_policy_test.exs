defmodule BridgeForTeams.MemberImPolicyTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{
    Accounts,
    MemberImPolicy,
    Memberships,
    Observability,
    Orgs,
    TeamWorkspaceBridge
  }

  setup do
    {:ok, owner} = Accounts.create_user(%{email: "owner@example.com", name: "Owner"})
    {:ok, admin} = Accounts.create_user(%{email: "admin@example.com", name: "Admin"})
    {:ok, member} = Accounts.create_user(%{email: "member@example.com", name: "Member"})
    {:ok, outsider} = Accounts.create_user(%{email: "outsider@example.com", name: "Outsider"})

    {:ok, org} =
      Orgs.create_org(%{
        name: "Policy Org",
        slug: "policy-org-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })

    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

    %{org: org, owner: owner, admin: admin, member: member, outsider: outsider}
  end

  test "defaults to both switches off and exposes via TeamWorkspaceBridge", %{org: org} do
    assert MemberImPolicy.policy(org) == %{
             require_directory_email_match: false,
             personal_im_attribution_suffix: false,
             disabled_personal_im_capabilities: [],
             standing_memory_enabled: true
           }

    assert {:ok,
            %{
              require_directory_email_match: false,
              personal_im_attribution_suffix: false,
              disabled_personal_im_capabilities: [],
              standing_memory_enabled: true
            }} = TeamWorkspaceBridge.member_im_policy(org.id)
  end

  test "controllable_capabilities/0 stays strictly aligned with ScopeCatalog.capabilities/0" do
    assert MemberImPolicy.controllable_capabilities() ==
             SalixStore.OAuth.LarkSuite.ScopeCatalog.capabilities()
  end

  test "supports independent org-level standing_memory_enabled toggle without polluting disabled_personal_im_capabilities",
       %{org: org, owner: owner} do
    # Putting "standing_memory" into disabled_personal_im_capabilities is rejected.
    assert {:error, :invalid_policy} =
             MemberImPolicy.set(
               org,
               %{"disabled_personal_im_capabilities" => ["standing_memory"]},
               actor_user_id: owner.id,
               actor_label: owner.email
             )

    # Disabling standing_memory_enabled keeps disabled_personal_im_capabilities empty
    # so Feishu/Lark MCP and HTTP capability gates stay completely unaffected.
    assert {:ok,
            %{
              standing_memory_enabled: false,
              disabled_personal_im_capabilities: []
            }} =
             MemberImPolicy.set(
               org,
               %{"standing_memory_enabled" => false},
               actor_user_id: owner.id,
               actor_label: owner.email
             )

    assert {:ok,
            %{
              standing_memory_enabled: false,
              disabled_personal_im_capabilities: []
            }} = TeamWorkspaceBridge.member_im_policy(org.id)
  end

  test "updates disabled_personal_im_capabilities with dedup, sort, validation, and audit", %{
    org: org,
    owner: owner
  } do
    assert {:ok,
            %{
              disabled_personal_im_capabilities: ["docs_write", "im_speak"]
            }} =
             MemberImPolicy.set(
               org,
               %{"disabled_personal_im_capabilities" => ["im_speak", "docs_write", "im_speak"]},
               actor_user_id: owner.id,
               actor_label: owner.email
             )

    assert {:ok,
            %{
              disabled_personal_im_capabilities: ["docs_write", "im_speak"]
            }} = TeamWorkspaceBridge.member_im_policy(org.id)

    assert [audit] =
             Observability.list_audit_logs(org.id,
               action: "org.member_im_policy.updated",
               result: "ok"
             )

    assert Map.has_key?(audit.metadata["before"], "disabled_personal_im_capabilities")
    assert Map.has_key?(audit.metadata["after"], "disabled_personal_im_capabilities")

    assert {:error, :invalid_policy} =
             MemberImPolicy.set(
               org,
               %{"disabled_personal_im_capabilities" => ["unknown_cap"]},
               actor_user_id: owner.id
             )

    assert {:error, :invalid_policy} =
             MemberImPolicy.set(
               org,
               %{"disabled_personal_im_capabilities" => "im_speak"},
               actor_user_id: owner.id
             )

    assert {:error, :invalid_policy} =
             MemberImPolicy.set(
               org,
               %{"disabled_personal_im_capabilities" => [123]},
               actor_user_id: owner.id
             )
  end

  test "owner and admin can update switches with audit; no-op writes no duplicate audit", %{
    org: org,
    owner: owner,
    admin: admin
  } do
    assert {:ok,
            %{
              require_directory_email_match: true,
              personal_im_attribution_suffix: false
            }} =
             MemberImPolicy.set(org, %{"require_directory_email_match" => true},
               actor_user_id: owner.id,
               actor_label: owner.email
             )

    # No-op does not write another audit row.
    assert {:ok,
            %{
              require_directory_email_match: true,
              personal_im_attribution_suffix: false
            }} =
             MemberImPolicy.set(org, %{"require_directory_email_match" => true},
               actor_user_id: owner.id,
               actor_label: owner.email
             )

    assert [audit1] =
             Observability.list_audit_logs(org.id,
               action: "org.member_im_policy.updated",
               result: "ok"
             )

    assert audit1.metadata["before"]["personal_im_attribution_suffix"] == "false"
    assert audit1.metadata["after"]["personal_im_attribution_suffix"] == "false"
    assert Map.has_key?(audit1.metadata["before"], "require_directory_email_match")
    assert Map.has_key?(audit1.metadata["after"], "require_directory_email_match")

    # Admin can update personal_im_attribution_suffix too.
    assert {:ok,
            %{
              require_directory_email_match: true,
              personal_im_attribution_suffix: true
            }} =
             MemberImPolicy.set(org, %{personal_im_attribution_suffix: true},
               actor_user_id: admin.id,
               actor_label: admin.email
             )

    assert {:ok,
            %{
              require_directory_email_match: true,
              personal_im_attribution_suffix: true
            }} = TeamWorkspaceBridge.member_im_policy(org.id)

    assert length(
             Observability.list_audit_logs(org.id,
               action: "org.member_im_policy.updated",
               result: "ok"
             )
           ) == 2
  end

  test "regular member and outsider are refused with :forbidden and denied audit", %{
    org: org,
    member: member,
    outsider: outsider
  } do
    assert {:error, :forbidden} =
             MemberImPolicy.set(org, %{"require_directory_email_match" => true},
               actor_user_id: member.id,
               actor_label: member.email
             )

    assert {:error, :forbidden} =
             MemberImPolicy.set(org, %{"personal_im_attribution_suffix" => true},
               actor_user_id: outsider.id,
               actor_label: outsider.email
             )

    denied =
      Observability.list_audit_logs(org.id,
        action: "org.member_im_policy.updated",
        result: "denied"
      )

    assert length(denied) == 2
  end

  test "rejects invalid or empty policy attrs", %{org: org, owner: owner} do
    assert {:error, :invalid_policy} =
             MemberImPolicy.set(org, %{}, actor_user_id: owner.id)

    assert {:error, :invalid_policy} =
             MemberImPolicy.set(org, %{"require_directory_email_match" => "yes"},
               actor_user_id: owner.id
             )
  end
end
