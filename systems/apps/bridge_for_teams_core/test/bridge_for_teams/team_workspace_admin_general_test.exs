defmodule BridgeForTeams.TeamWorkspaceAdminGeneralTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    Orgs,
    TeamWorkspaceAdminGeneral,
    TeamWorkspaceBridge
  }

  alias BridgeForTeams.Schema.{AuditLog, Organization, OrgMemberCommaBinding, ReconcileOutbox}

  @icon "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
  @opus %{"kind" => "catalog", "model" => "claude-opus-4-8", "allow_paid" => false}
  @haiku %{"kind" => "catalog", "model" => "claude-haiku-4-5", "allow_paid" => false}

  setup do
    org = org!("acme")
    other_org = org!("globex")

    owner = user!("owner")
    admin = user!("admin")
    member = user!("member")

    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

    bind!(org, owner, "cu_owner", "ws_owner")
    bind!(org, admin, "cu_admin", "ws_admin")
    bind!(org, member, "cu_member", "ws_member")

    %{org: org, other_org: other_org, admin: admin}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp org!(name) do
    {:ok, org} = Orgs.create_org(%{name: name, slug: "#{name}-#{uniq()}"})
    org
  end

  defp user!(name) do
    {:ok, user} = Accounts.create_user(%{email: "#{name}-#{uniq()}@acme.test", name: name})
    user
  end

  defp bind!(org, user, comma_user_id, workspace_id) do
    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: org.id,
      user_id: user.id,
      comma_email: "#{comma_user_id}@comma.test",
      comma_user_id: comma_user_id,
      team_workspace_id: workspace_id,
      binding_version: 1,
      status: "active"
    })
    |> Repo.insert!()
  end

  defp principal(comma_user_id, source \\ "comma_client") do
    %{
      comma_user_id: comma_user_id,
      kind: "registered",
      email: "#{comma_user_id}@comma.test",
      email_verified: true,
      status: "active",
      source: source,
      name: comma_user_id
    }
  end

  defp audits(org, action) do
    Repo.all(
      from(a in AuditLog,
        where: a.org_id == ^org.id and a.action == ^action,
        order_by: [asc: a.created_at]
      )
    )
  end

  defp pending_projection_rows(org) do
    Repo.all(
      from(r in ReconcileOutbox,
        where:
          r.op == "team_workspace_projection" and r.aggregate_id == ^org.id and
            r.status == "pending"
      )
    )
  end

  defp general(cu, attrs, source \\ "comma_client"),
    do:
      TeamWorkspaceAdminGeneral.update_org_general(
        principal(cu, source),
        %{workspace_id: "ws_#{String.trim_leading(cu, "cu_")}"},
        attrs
      )

  defp models(cu, attrs, source \\ "comma_client"),
    do:
      TeamWorkspaceAdminGeneral.update_org_models(
        principal(cu, source),
        %{workspace_id: "ws_#{String.trim_leading(cu, "cu_")}"},
        attrs
      )

  describe "update_org_general/4" do
    test "owner and admin change the profile, project it, and audit the source", %{org: org} do
      slug = "acme-renamed-#{uniq()}"

      assert {:ok, dto} =
               general("cu_owner", %{
                 "name" => "  Acme Renamed ",
                 "slug" => String.upcase(slug),
                 "icon" => @icon,
                 "default_locale" => "zh_Hans"
               })

      assert %{
               "org_id" => org_id,
               "name" => "Acme Renamed",
               "slug" => ^slug,
               "default_locale" => "zh_Hans",
               "has_icon" => true,
               "team_projection_version" => 1
             } = dto

      assert org_id == org.id
      assert dto["icon_hash"] == :crypto.hash(:sha256, @icon) |> Base.encode16(case: :lower)
      refute Map.has_key?(dto, "icon")
      assert [_] = pending_projection_rows(org)

      assert [audit] = audits(org, "org.settings.updated")
      assert audit.result == "ok"
      assert audit.metadata["source"] == "comma_client"
      assert audit.metadata["comma_user_id"] == "cu_owner"
      assert audit.metadata["workspace_id"] == "ws_owner"

      # An Agent tool call of an admin clears the icon with "".
      assert {:ok, %{"has_icon" => false, "icon_hash" => nil, "team_projection_version" => 2}} =
               general("cu_admin", %{icon: ""}, "comma_agent")

      assert Repo.get!(Organization, org.id).icon == nil
      assert [_, agent_audit] = audits(org, "org.settings.updated")
      assert agent_audit.metadata["source"] == "comma_agent"
      assert agent_audit.metadata["comma_user_id"] == "cu_admin"
    end

    test "refused values name their reason and change nothing", %{org: org, other_org: other} do
      for {attrs, code, field} <- [
            {%{"slug" => other.slug}, :slug_taken, "slug"},
            {%{"slug" => "settings"}, :reserved_slug, "slug"},
            {%{"slug" => "Bad Slug!"}, :invalid_slug, "slug"},
            {%{"name" => "x"}, :invalid_name, "name"},
            {%{"name" => nil}, :invalid_name, "name"},
            {%{"icon" => "https://example.com/logo.png"}, :invalid_icon, "icon"},
            {%{"default_locale" => "fr"}, :invalid_locale, "default_locale"}
          ] do
        assert {:error, {^code, %{"fields" => fields}}} = general("cu_owner", attrs),
               inspect(attrs)

        assert [_ | _] = fields[field], inspect({attrs, fields})
      end

      # Internal fields never pass through, alone or beside a valid field.
      for field <- ~w(status billing_account_id salix_tenant_id team_projection_version) do
        assert {:error, {:unsupported_field, %{"fields" => %{^field => _}}}} =
                 general("cu_owner", %{"name" => "Acme 2", field => "x"})
      end

      assert {:error, {:empty_update, _}} = general("cu_owner", %{})

      stored = Repo.get!(Organization, org.id)
      assert {stored.name, stored.slug, stored.status} == {org.name, org.slug, "active"}
      assert stored.team_projection_version == 0
      assert pending_projection_rows(org) == []

      # The taken slug hit the unique index inside the locked transaction; its
      # refusal row is written after the rollback, with the Comma source.
      assert [failed | _] =
               org |> audits("org.settings.updated") |> Enum.filter(&(&1.result == "failed"))

      assert failed.metadata["source"] == "comma_client"
      assert failed.metadata["workspace_id"] == "ws_owner"
    end
  end

  describe "update_org_models/4" do
    test "admin sets the model policy, which Team Workspaces project", %{org: org} do
      assert {:ok, dto} =
               models(
                 "cu_admin",
                 %{"allowed_models" => [@opus, @haiku], "default_task_model" => @opus},
                 "comma_agent"
               )

      assert %{
               "allowed_models" => [@opus, @haiku],
               "default_task_model" => @opus,
               "default_router_model" => nil,
               "team_projection_version" => 1
             } = dto

      assert [_] = pending_projection_rows(org)

      assert [audit] = audits(org, "org.model_settings.updated")
      assert audit.metadata["source"] == "comma_agent"
      assert audit.metadata["workspace_id"] == "ws_admin"

      # An absent field keeps its value; null follows the platform model.
      assert {:ok, %{"allowed_models" => [@opus, @haiku], "default_task_model" => nil}} =
               models("cu_owner", %{"default_task_model" => nil})
    end

    test "refused model choices change nothing", %{org: org} do
      {:ok, _} = models("cu_owner", %{"allowed_models" => [@opus]})

      assert {:error, {:default_model_not_allowed, %{"fields" => %{"default_task_model" => _}}}} =
               models("cu_owner", %{"default_task_model" => @haiku})

      assert {:error, {:invalid_model_settings, %{"fields" => %{"allowed_models" => _}}}} =
               models("cu_owner", %{
                 "allowed_models" => [
                   %{"kind" => "catalog", "model" => "no-such-model-#{uniq()}"}
                 ]
               })

      assert {:error, {:invalid_model_settings, _}} =
               models("cu_owner", %{"allowed_models" => "everything"})

      assert {:error, {:invalid_model_settings, _}} =
               models("cu_owner", %{
                 "default_router_model" => %{
                   "kind" => "catalog",
                   "model" => "gpt-5.5",
                   "platform" => true
                 }
               })

      assert {:error, {:unsupported_field, _}} =
               models("cu_owner", %{"allowed_models" => [], "name" => "Sneaky"})

      stored = Repo.get!(Organization, org.id)
      assert stored.allowed_models == [@opus]
      assert stored.default_task_model == nil
      assert stored.team_projection_version == 1
    end

    test "with a platform Router the default Router model is not written", %{org: org} do
      SalixAgent.TestSupport.configure_platform_models!()

      {:ok, key} =
        SalixAgent.AccountPool.create(SalixAgent.AccountPool.platform_tenant(), %{
          "credential_kind" => "provider_api_key",
          "source" => "openrouter",
          "api_key" => "sk-or-v1-platform-router-0000"
        })

      on_exit(fn ->
        SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [
          key["id"]
        ])

        SalixAgent.PlatformRouter.delete(org.salix_tenant_id)
      end)

      {:ok, _} =
        SalixAgent.PlatformRouter.put(org.salix_tenant_id, %{
          "model" => "gpt-5.5",
          "billing" => "deduct"
        })

      assert {:error, {:invalid_model_settings, %{"fields" => %{"default_router_model" => _}}}} =
               models("cu_owner", %{"default_router_model" => @opus})

      assert {:ok, %{"default_router_model" => nil, "default_task_model" => @opus}} =
               models("cu_owner", %{
                 "default_router_model" => @opus,
                 "default_task_model" => @opus
               })
    end
  end

  test "a member, a just-demoted admin, and a foreign org are refused", %{
    org: org,
    other_org: other,
    admin: admin
  } do
    assert {:error, :insufficient_role} = general("cu_member", %{"name" => "Mine"})

    assert {:error, :insufficient_role} =
             models("cu_member", %{"allowed_models" => []}, "comma_agent")

    assert [denied] = audits(org, "team_workspace.update_org")
    assert denied.result == "denied"
    assert denied.metadata["comma_user_id"] == "cu_member"

    assert [%{metadata: %{"source" => "comma_agent"}}] =
             audits(org, "team_workspace.manage_models")

    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "member")
    assert {:error, :insufficient_role} = general("cu_admin", %{"name" => "Still admin?"})
    assert {:error, :insufficient_role} = models("cu_admin", %{"allowed_models" => []})

    assert {:error, :not_bound} =
             TeamWorkspaceAdminGeneral.update_org_general(
               principal("cu_owner"),
               %{org_id: other.id},
               %{"name" => "Taken over"}
             )

    assert {:error, :guest_not_allowed} =
             TeamWorkspaceAdminGeneral.update_org_general(
               Map.put(principal("cu_owner"), :kind, "guest"),
               %{workspace_id: "ws_owner"},
               %{"name" => "Guest"}
             )

    assert Repo.get!(Organization, org.id).name == org.name
    assert Repo.get!(Organization, other.id).name == other.name
  end

  test "TeamWorkspaceBridge returns plain data over the port", %{org: org} do
    assert {:ok, %{"name" => "Acme Port", "org_id" => org_id}} =
             TeamWorkspaceBridge.update_org_general(
               principal("cu_owner"),
               %{workspace_id: "ws_owner"},
               %{"name" => "Acme Port"},
               %{request_id: "req-port"}
             )

    assert org_id == org.id
    assert [%{request_id: "req-port"}] = audits(org, "org.settings.updated")

    assert {:ok, %{"allowed_models" => []}} =
             TeamWorkspaceBridge.update_org_models(
               principal("cu_owner"),
               %{workspace_id: "ws_owner"},
               %{"allowed_models" => []},
               %{}
             )
  end
end
