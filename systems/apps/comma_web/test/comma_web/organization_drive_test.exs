defmodule CommaWeb.OrganizationDriveTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, Orgs, Repo}
  alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding, OrgMembership, Project}
  alias Ecto.Adapters.SQL.Sandbox
  alias SalixAgent.{FileBackend, Principal, Tools}
  alias SalixStore.Ids

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    bft_owner = Sandbox.start_owner!(Repo, shared: true)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      Sandbox.stop_owner(bft_owner)
      Sandbox.mode(Repo, :auto)
      Sandbox.stop_owner(billing_owner)

      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Sandbox.mode(BillingCore.Repo, :auto)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-#{unique()}"})
    %{org: org, a: team_member!(org), b: team_member!(org, org.salix_tenant_id)}
  end

  test "two Team Workspaces and a CFT Swarm use one Drive and reject stale ETags", ctx do
    %{org: org, a: a, b: b} = ctx
    swarm = swarm!(org)
    path = "/org/notes/readme.md"

    assert {_result, []} = Tools.write_file(%{"path" => path, "content" => "shared"}, a.tool)
    assert Tools.read_file(%{"path" => path}, b.tool) =~ "shared"
    assert Tools.list_files(%{"prefix" => "/org/notes/"}, swarm) == path
    assert Tools.read_file(%{"path" => path}, swarm) =~ "shared"

    %{"etag" => etag} = Jason.decode!(Tools.stat_file(%{"path" => path}, b.tool))
    parent = SystemsRuntime.Proc.self()

    writers =
      [{b.tool, "member edit"}, {swarm, "swarm edit"}]
      |> Enum.map(fn {writer, body} ->
        SystemsRuntime.Task.async(fn ->
          stream =
            Stream.map([body], fn chunk ->
              SystemsRuntime.Proc.send(
                parent,
                {:precondition_checked, SystemsRuntime.Proc.self()}
              )

              receive do
                :write_body -> chunk
              end
            end)

          {body, FileBackend.prepare_write_stream(writer, path, stream, if_match: etag)}
        end)
      end)

    ready =
      Enum.map(writers, fn _ ->
        receive do
          {:precondition_checked, writer} -> writer
        end
      end)

    Enum.each(ready, &SystemsRuntime.Proc.send(&1, :write_body))
    results = SystemsRuntime.Task.await_many(writers, :infinity)

    assert [{winner, {:ok, nil}}] = Enum.filter(results, &match?({_, {:ok, nil}}, &1))

    assert [{_, {:error, :precondition}}] =
             Enum.filter(results, &match?({_, {:error, :precondition}}, &1))

    assert {:ok, ^winner, false} = FileBackend.read(a.tool, path)

    assert {_result, []} =
             Tools.edit_file(%{"path" => path, "old" => winner, "new" => "final"}, a.tool)

    assert {:ok, "final", false} = FileBackend.read(swarm, path)
  end

  test "an organization can only list and mutate its own paths", %{org: org, a: a} do
    {:ok, other_org} = Orgs.create_org(%{name: "Elsewhere", slug: "other-#{unique()}"})
    other = team_member!(other_org)
    path = "/org/only-acme.txt"
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, path, "Acme")
    assert {:error, :not_found} = FileBackend.read(other.tool, path)
    assert FileBackend.list(other.tool, "/org") == []

    %{"etag" => etag} = Jason.decode!(Tools.stat_file(%{"path" => path}, a.tool))

    assert {:error, :precondition} =
             FileBackend.prepare_write(other.tool, path, "wrong", if_match: etag)

    assert {_result, []} =
             Tools.write_file(
               %{
                 "org_id" => org.id,
                 "tenant_id" => org.salix_tenant_id,
                 "path" => path,
                 "content" => "Other"
               },
               other.tool
             )

    assert {:ok, "Acme", false} = FileBackend.read(a.tool, path)
    assert {:ok, "Other", false} = FileBackend.read(other.tool, path)
    assert_denied(%{other.tool | group_id: a.tool.group_id}, path)
  end

  test "personal and guest Workspaces have no Organization Drive", %{org: org} do
    for kind <- ["standard", "guest"] do
      user = comma_user!()
      tool = tool_context(user, Ids.new_group_id(org.salix_tenant_id))
      insert_workspace!(kind, user, tool, Ids.new_tenant_id(), %{})
      assert_denied(tool, "/org/private.txt")
    end
  end

  test "relative org paths stay in each Agent Workspace", %{a: a} do
    user = comma_user!()
    tenant = Ids.new_tenant_id()
    personal = tool_context(user, Ids.new_group_id(tenant))
    insert_workspace!("standard", user, personal, tenant, %{})
    path = "org/local.md"

    for {tool, content} <- [{personal, "personal file"}, {a.tool, "team private file"}] do
      assert {_result, [%{"type" => "vfs_write"}] = events} =
               Tools.write_file(%{"path" => path, "content" => content}, tool)

      assert {:ok, _result} =
               SalixAgent.AgentWorkspace.seed_operation(
                 tool.agent_id,
                 "local-file",
                 %{},
                 events
               )

      assert Tools.read_file(%{"path" => path}, tool) =~ content
      assert Tools.list_files(%{"prefix" => "org"}, tool) == path
      assert path in FileBackend.list(tool)
    end

    assert {:error, :not_found} = FileBackend.read(a.tool, "/org/local.md")
    assert {:error, :invalid_organization_drive_path} = FileBackend.read(a.tool, "/x/../org/in")
    assert {:error, :invalid_organization_drive_path} = FileBackend.read(a.tool, "/org/../x")
  end

  test "a live binding is required even before the Workspace projection has caught up",
       %{org: org, a: a, b: b} do
    path = "/org/revocation.txt"
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, path, "retained")

    for status <- ["suspended", "unbound"] do
      update_binding(a.binding, status)
      assert_denied(a.tool, path)
      assert {:ok, "retained", false} = FileBackend.read(b.tool, path)
    end

    update_binding(a.binding, "active")

    Repo.delete_all(
      from(m in OrgMembership, where: m.org_id == ^org.id and m.user_id == ^a.binding.user_id)
    )

    assert_denied(a.tool, path)
    assert {:ok, "retained", false} = FileBackend.read(b.tool, path)
  end

  test "disabling the organization revokes Team Workspace and Swarm access", %{org: org, a: a} do
    swarm = swarm!(org)
    path = "/org/org-status.txt"
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, path, "retained")
    Repo.update_all(from(o in Organization, where: o.id == ^org.id), set: [status: "suspended"])
    assert_denied(a.tool, path)
    assert_denied(swarm, path)
  end

  test "paths that leave or enter /org through traversal are rejected", %{a: a} do
    for path <- ["/org/../drive/secrets.txt", "/org/x/../../out", "/x/../org/in", "/org/a\0b"] do
      assert {:error, :invalid_organization_drive_path} = FileBackend.read(a.tool, path)

      assert {:error, :invalid_organization_drive_path} =
               FileBackend.prepare_write(a.tool, path, "invalid")

      assert {:error, :invalid_organization_drive_path} = FileBackend.list(a.tool, path)
    end

    assert_raise RuntimeError, ~r/invalid_organization_drive_path/, fn ->
      Tools.read_file(%{"path" => "/org/../.runtime/skills/index.md"}, a.tool)
    end
  end

  defp assert_denied(tool, path) do
    assert {:error, :forbidden} = FileBackend.read(tool, path)
    assert {:error, :forbidden} = FileBackend.prepare_write(tool, path, "denied")
    assert {:error, :forbidden} = FileBackend.list(tool, "/org")
  end

  defp update_binding(binding, status) do
    Repo.update_all(from(b in OrgMemberCommaBinding, where: b.id == ^binding.id),
      set: [status: status]
    )
  end

  defp team_member!(org, tenant \\ Ids.new_tenant_id()) do
    user = comma_user!()
    {:ok, member} = Accounts.create_user(%{email: user["email"], name: "Member"})
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    tool = tool_context(user, Ids.new_group_id(tenant))

    binding =
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: member.id,
        comma_email: user["email"],
        comma_user_id: user["id"],
        binding_version: 1,
        status: "provisioning"
      })
      |> Repo.insert!()

    workspace =
      insert_workspace!("team", user, tool, tenant, %{
        org_id: org.id,
        org_name: org.name,
        org_salix_tenant_id: org.salix_tenant_id,
        bft_user_id: member.id,
        binding_version: 1,
        binding_id: binding.id
      })

    binding =
      binding
      |> Ecto.Changeset.change(team_workspace_id: workspace.id, status: "active")
      |> Repo.update!()

    %{
      tool: %{tool | trusted_origin: Principal.station_origin("device", user["id"])},
      binding: binding
    }
  end

  defp comma_user! do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "member-#{unique()}@example.com"})
    user
  end

  defp tool_context(user, group) do
    %{
      agent_id: Ids.new_agent_id(group),
      group_id: group,
      trusted_origin: %{"principal_ref" => %{"subject_id" => user["id"]}}
    }
  end

  defp insert_workspace!(kind, user, tool, tenant, extra) do
    attrs = %{
      id: "wsp_#{unique()}",
      name: "Workspace",
      kind: kind,
      status: "active",
      owner_user_id: user["id"],
      billing_owner_id: "ba_#{unique()}",
      salix_tenant_id: tenant,
      salix_group_id: tool.group_id,
      group_generation: "test-generation",
      salix_router_agent_id: tool.agent_id
    }

    Comma.Repo.insert!(struct!(Comma.Data.Workspace, Map.merge(attrs, extra)))
  end

  defp swarm!(org) do
    group = Ids.new_group_id(org.salix_tenant_id)

    %Project{}
    |> Project.changeset(%{
      name: "Operations",
      slug: "ops",
      org_id: org.id,
      salix_group_id: group
    })
    |> Repo.insert!()

    %{agent_id: Ids.new_agent_id(group), group_id: group}
  end

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
