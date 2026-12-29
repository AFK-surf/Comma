defmodule CommaWeb.OrganizationDriveTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Plug.Conn
  import Plug.Test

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

  test "a privacy Swarm's chat Worker only reads /org, and only for an internal chat",
       %{org: org, a: a} do
    swarm = swarm!(org)
    path = "/org/handbook.md"
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, path, "public facts")

    # The policy reaches the mount through the round's disclosure, as in a round.
    as = fn policy ->
      swarm
      |> Map.delete(:privacy_cft_policy)
      |> Map.put(:tool_disclosure, %{"privacy_cft_policy" => policy})
    end

    internal = as.("internal")
    assert {:ok, "public facts", false} = FileBackend.read(internal, path)
    assert path in FileBackend.list(internal, "/org")
    assert {:error, :forbidden} = FileBackend.prepare_write(internal, path, "changed")
    assert {:error, :forbidden} = FileBackend.prepare_write(internal, "/org/new.md", "new")
    assert {:error, :forbidden} = FileBackend.prepare_delete(internal, path)

    for policy <- ["external", "unbound"], do: assert_denied(as.(policy), path)

    # An external chat's Worker reads what is under /org/external, and only that.
    outside = "/org/external/faq.md"
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, outside, "for customers")
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, "/org/external-prices.md", "internal")

    triage =
      swarm
      |> Map.merge(%{group_triage_policy: :read_only})
      |> Map.put(:trusted_origins, [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => "cnv1_own",
          "group_triage" => %{
            "provider" => "telegram",
            "connect_id" => "con_tg",
            "chat_id" => "-1001",
            "thread_key" => "",
            "external" => true
          }
        }
      ])

    for external <- [as.("external"), triage] do
      assert {:ok, "for customers", false} = FileBackend.read(external, outside)
      assert FileBackend.list(external, "/org/external") == [outside]
      assert {:error, :forbidden} = FileBackend.list(external, "/org")
      assert {:error, :forbidden} = FileBackend.read(external, "/org/external-prices.md")
      assert {:error, :forbidden} = FileBackend.prepare_write(external, outside, "changed")
      assert {:error, :forbidden} = FileBackend.prepare_delete(external, outside)
      assert_denied(external, path)
    end

    assert_denied(as.("unbound"), outside)

    assert {:ok, "public facts", false} = FileBackend.read(a.tool, path)
  end

  test "a Team Collaborative Task's Worker reads /org for a live member of the org, and never writes",
       %{org: org, a: a, b: b} do
    path = "/org/handbook.md"
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, path, "public facts")
    host = workspace_of(a)

    collab =
      team_collaboration_group!(host, %{
        "surface" => "comma",
        "product_owner_type" => "workspace",
        "product_owner_id" => host.id,
        "billing_account_id" => BillingCore.TeamWorkspacePools.member_billing_account_id(host.id)
      })

    legacy =
      team_collaboration_group!(host, %{
        "surface" => "bridge",
        "product_owner_type" => "organization",
        "product_owner_id" => org.id,
        "billing_account_id" => "ba_teams_" <> org.id,
        "host_workspace_id" => host.id
      })

    assert {:ok, "public facts", false} =
             FileBackend.read(legacy.(b.user, "team_restricted"), path)

    # A member who is not the host asks: the Worker reads, stats and lists.
    member = collab.(b.user, "team_restricted")
    assert {:ok, "public facts", false} = FileBackend.read(member, path)
    assert path in FileBackend.list(member, "/org")
    assert Tools.read_file(%{"path" => path}, member) =~ "public facts"

    # The mount refuses every write, edit and delete, whoever asks.
    for worker <- [member, collab.(a.user, "team_restricted")] do
      assert {:error, :forbidden} = FileBackend.prepare_write(worker, path, "changed")
      assert {:error, :forbidden} = FileBackend.prepare_write(worker, "/org/new.md", "new")
      assert {:error, :forbidden} = FileBackend.prepare_delete(worker, path)
    end

    assert {:error, :invalid_organization_drive_path} =
             FileBackend.read(member, "/org/../drive/secrets.txt")

    # A guest, a person of another org, and the personal Collaborative Task
    # Worker read nothing.
    {:ok, other_org} = Orgs.create_org(%{name: "Elsewhere", slug: "else-#{unique()}"})
    assert_denied(collab.(comma_user!(), "team_restricted"), path)
    assert_denied(collab.(team_member!(other_org).user, "team_restricted"), path)
    assert_denied(collab.(b.user, "restricted"), path)

    # A member whose binding is suspended reads nothing more.
    update_binding(b.binding, "suspended")
    assert_denied(member, path)
    assert {:ok, "public facts", false} = FileBackend.read(a.tool, path)
  end

  test "Team Workspace HTTP Drive endpoints list, upload, download, delete, and share files with /org",
       %{org: org, a: a, b: b} do
    opts = CommaWeb.Router.init([])
    {:ok, sess_a} = Comma.Accounts.create_session(a.user["id"])
    {:ok, sess_b} = Comma.Accounts.create_session(b.user["id"])
    group_a = a.tool.group_id
    group_b = b.tool.group_id

    # Empty Organization Drive reports writable: true.
    tree =
      http_call(opts, :get, "/v1/comma/groups/#{group_a}/drive/tree", sess_a["token"])
      |> json_resp(200)

    assert tree["writable"] == true
    assert tree["truncated"] == false
    assert tree["entries"] == []

    # Member A uploads via HTTP PUT; member B lists & downloads via HTTP and Agent VFS reads /org.
    uploaded =
      http_call(
        opts,
        :put,
        drive_file_url(group_a, "docs/spec.txt"),
        sess_a["token"],
        "hello team",
        "application/octet-stream"
      )
      |> json_resp(200)

    assert uploaded["path"] == "docs/spec.txt"
    assert uploaded["size"] == 10
    assert is_binary(uploaded["etag"]) and uploaded["etag"] != ""

    tree_b =
      http_call(opts, :get, "/v1/comma/groups/#{group_b}/drive/tree", sess_b["token"])
      |> json_resp(200)

    assert tree_b["writable"] == true

    assert [
             %{
               "path" => "docs/spec.txt",
               "name" => "spec.txt",
               "kind" => "file",
               "size" => 10,
               "etag" => etag
             }
           ] =
             tree_b["entries"]

    assert etag == uploaded["etag"]

    downloaded = http_call(opts, :get, drive_file_url(group_b, "docs/spec.txt"), sess_b["token"])
    assert downloaded.status == 200
    assert downloaded.resp_body == "hello team"
    assert get_resp_header(downloaded, "cache-control") == ["private, no-store"]
    assert get_resp_header(downloaded, "x-content-type-options") == ["nosniff"]

    assert {:ok, "hello team", false} = FileBackend.read(b.tool, "/org/docs/spec.txt")

    # Agent writes /org/from-agent.md -> immediately visible over HTTP.
    assert {:ok, nil} = FileBackend.prepare_write(a.tool, "/org/from-agent.md", "agent note")
    agent_dl = http_call(opts, :get, drive_file_url(group_b, "from-agent.md"), sess_b["token"])
    assert agent_dl.status == 200
    assert agent_dl.resp_body == "agent note"

    # Stale expected_etag returns 409 :changed; matching expected_etag updates.
    assert %{"error" => "changed"} =
             http_call(
               opts,
               :put,
               drive_file_url(group_a, "docs/spec.txt", "stale-etag"),
               sess_a["token"],
               "conflict",
               "application/octet-stream"
             )
             |> json_resp(409)

    updated =
      http_call(
        opts,
        :put,
        drive_file_url(group_a, "docs/spec.txt", etag),
        sess_a["token"],
        "v2",
        "application/octet-stream"
      )
      |> json_resp(200)

    assert updated["size"] == 2
    assert updated["etag"] != etag

    # Path traversal is rejected with 400 invalid_drive_path.
    for bad <- ["", "/abs.txt", "../escape.txt", "a/../../b", "a\\b"] do
      assert %{"error" => "invalid_drive_path"} =
               http_call(
                 opts,
                 :put,
                 drive_file_url(group_a, bad),
                 sess_a["token"],
                 "bad",
                 "application/octet-stream"
               )
               |> json_resp(400)
    end

    # Cross-org member cannot touch Org A's group or read Org A's files.
    {:ok, other_org} = Orgs.create_org(%{name: "Other", slug: "other-http-#{unique()}"})
    other = team_member!(other_org)
    {:ok, sess_other} = Comma.Accounts.create_session(other.user["id"])

    assert http_call(opts, :get, "/v1/comma/groups/#{group_a}/drive/tree", sess_other["token"])
           |> json_resp(404)

    assert http_call(
             opts,
             :put,
             drive_file_url(group_a, "docs/spec.txt"),
             sess_other["token"],
             "hack",
             "application/octet-stream"
           )
           |> json_resp(404)

    # Suspending member A's binding immediately blocks HTTP list, download, upload, and delete.
    update_binding(a.binding, "suspended")

    assert http_call(opts, :get, "/v1/comma/groups/#{group_a}/drive/tree", sess_a["token"])
           |> json_resp(403)

    assert http_call(opts, :get, drive_file_url(group_a, "docs/spec.txt"), sess_a["token"])
           |> json_resp(403)

    assert http_call(
             opts,
             :put,
             drive_file_url(group_a, "docs/spec.txt"),
             sess_a["token"],
             "revoked",
             "application/octet-stream"
           )
           |> json_resp(403)

    assert http_call(opts, :delete, drive_file_url(group_a, "docs/spec.txt"), sess_a["token"])
           |> json_resp(403)

    # Delete with stale expected_etag returns 409 :changed and preserves the newer version.
    assert %{"error" => "changed"} =
             http_call(
               opts,
               :delete,
               drive_file_url(group_b, "docs/spec.txt", etag),
               sess_b["token"]
             )
             |> json_resp(409)

    assert {:ok, "v2", false} = FileBackend.read(b.tool, "/org/docs/spec.txt")

    # Active member B can delete with the current expected_etag; subsequent GET returns 404.
    assert %{"deleted" => true, "path" => "docs/spec.txt"} =
             http_call(
               opts,
               :delete,
               drive_file_url(group_b, "docs/spec.txt", updated["etag"]),
               sess_b["token"]
             )
             |> json_resp(200)

    assert http_call(opts, :get, drive_file_url(group_b, "docs/spec.txt"), sess_b["token"])
           |> json_resp(404)

    assert {:error, :not_found} = FileBackend.read(b.tool, "/org/docs/spec.txt")
    assert org.id != other_org.id
  end

  test "OrganizationDriveBrowse rejects concurrent upload overwrite with :changed and paginates via cursor",
       %{org: org, a: a, b: b} do
    # Seed initial file, then stream an upload from A while B replaces the file mid-stream.
    assert {:ok, _} =
             CommaWeb.OrganizationDriveBrowse.write_file(
               a.user["id"],
               a.tool.group_id,
               "race.txt",
               ["v1"]
             )

    racing_stream =
      Stream.map(["from-a"], fn chunk ->
        assert {:ok, _} =
                 CommaWeb.OrganizationDriveBrowse.write_file(
                   b.user["id"],
                   b.tool.group_id,
                   "race.txt",
                   ["from-b"]
                 )

        chunk
      end)

    assert {:error, :changed} =
             CommaWeb.OrganizationDriveBrowse.write_file(
               a.user["id"],
               a.tool.group_id,
               "race.txt",
               racing_stream
             )

    assert {:ok, "from-b", false} = FileBackend.read(a.tool, "/org/race.txt")

    # Cursor pagination walks all entries cleanly without gaps or duplicates.
    for name <- ["a.txt", "b.txt", "c.txt", "d.txt"] do
      assert {:ok, _} =
               CommaWeb.OrganizationDriveBrowse.write_file(
                 a.user["id"],
                 a.tool.group_id,
                 name,
                 [name]
               )
    end

    {:ok, page1} = CommaWeb.OrganizationDriveBrowse.tree(org.salix_tenant_id, limit: 2)
    assert page1["truncated"] == true
    assert Enum.map(page1["entries"], & &1["path"]) == ["a.txt", "b.txt"]
    assert page1["next_cursor"] == "b.txt"

    {:ok, page2} =
      CommaWeb.OrganizationDriveBrowse.tree(org.salix_tenant_id,
        limit: 2,
        cursor: page1["next_cursor"]
      )

    assert page2["truncated"] == true
    assert Enum.map(page2["entries"], & &1["path"]) == ["c.txt", "d.txt"]
    assert page2["next_cursor"] == "d.txt"

    {:ok, page3} =
      CommaWeb.OrganizationDriveBrowse.tree(org.salix_tenant_id,
        limit: 2,
        cursor: page2["next_cursor"]
      )

    assert page3["truncated"] == false
    assert page3["next_cursor"] == nil
    assert Enum.map(page3["entries"], & &1["path"]) == ["race.txt"]
  end

  test "OrganizationDriveBrowse rejects uploads exceeding max_write_bytes without leaving a manifest entry",
       %{a: a} do
    chunk = :binary.copy("a", 1_048_576)
    oversized_stream = Stream.repeatedly(fn -> chunk end) |> Stream.take(51)

    assert {:error, :file_too_large} =
             CommaWeb.OrganizationDriveBrowse.write_file(
               a.user["id"],
               a.tool.group_id,
               "too-big.bin",
               oversized_stream
             )

    assert {:error, :not_found} = FileBackend.read(a.tool, "/org/too-big.bin")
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

  defp workspace_of(%{binding: binding}),
    do: Comma.Repo.get!(Comma.Data.Workspace, binding.team_workspace_id)

  # A Collaborative Task Group that the Team Workspace `host` started, as
  # `CommaWeb.SalixClient.create_collaborative_task/2` makes it, with its
  # `team_collaboration_worker`, and a tool context of that Worker for a round
  # woken by `user`'s message in the Task. `"team_restricted"` takes the
  # disclosure the Worker's real round config gives; another policy name
  # stands in for a Worker of that policy.
  defp team_collaboration_group!(host, payer) do
    group = Ids.new_group_id(host.salix_tenant_id)

    assert {:ok, _tenant} =
             Salix.Control.Tenants.create_preallocated(%{"name" => "Team"}, host.salix_tenant_id)

    assert {:ok, _group} =
             Salix.Control.Groups.create_preallocated(
               %{
                 "name" => "Task together",
                 "purpose" => "collaboration",
                 "hidden" => true,
                 "router_agent_id" => nil,
                 "billing_owner" =>
                   Map.merge(payer, %{
                     "home_group_id" => host.salix_group_id,
                     "salix_tenant_id" => host.salix_tenant_id,
                     "salix_group_id" => group
                   })
               },
               host.salix_tenant_id,
               group
             )

    assert {:ok, %{"agent_id" => agent}} =
             SalixAgent.Control.create_owned_preallocated(
               %{
                 "group_id" => group,
                 "role" => "worker",
                 "name" => "Task together",
                 "purpose" => SalixAgent.CollaborationPolicy.team_purpose(),
                 "runtime_config" => %{"kind" => "internal"}
               },
               host.salix_tenant_id,
               Ids.new_agent_id(group)
             )

    assert {:ok, %{tool_disclosure: disclosure}} =
             SalixAgent.RoundConfig.build_runtime_session_config(agent, "worker", %{})

    assert disclosure["collaboration_policy"] == "team_restricted"

    fn user, policy ->
      %{
        agent_id: agent,
        group_id: group,
        tool_disclosure:
          if(policy == "team_restricted",
            do: disclosure,
            else: %{"collaboration_policy" => policy}
          ),
        acting: {:person, task_message_origin(group, user["id"]), nil}
      }
    end
  end

  # The origin a person's message in an `agent_task` gives the Worker's round
  # (`SalixIM.ConversationDelivery`): the sealed provider principal ref of the
  # message's author and the authority sealed beside it.
  defp task_message_origin(group, user_id) do
    ref =
      SalixIM.ProviderPrincipalRef.seal(%{
        "source_actor_type" => "user",
        "group_id" => group,
        "subject_id" => user_id
      })

    {:ok, encoded} = Principal.encode({:comma_user, user_id})

    %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "user",
      "participant_id" => "prt_" <> user_id,
      "principal_ref" => ref,
      "authority" => Principal.command(encoded)
    }
  end

  defp update_binding(binding, status) do
    Repo.update_all(from(b in OrgMemberCommaBinding, where: b.id == ^binding.id),
      set: [status: status]
    )
  end

  test "drive.status reports the Organization Drive only where the round reaches it", ctx do
    status = Jason.decode!(Tools.Drive.status(%{}, ctx.a.tool))

    assert status["organization_drive"] == %{
             "mount" => "/org",
             "available" => true,
             "writable" => true
           }

    outsider = comma_user!()
    elsewhere = tool_context(outsider, Ids.new_group_id(Ids.new_tenant_id()))

    refute Map.has_key?(Jason.decode!(Tools.Drive.status(%{}, elsewhere)), "organization_drive")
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
      tool: %{tool | acting: {:person, Principal.station_origin("device", user["id"]), nil}},
      binding: binding,
      user: user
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
      acting: {:person, %{"principal_ref" => %{"subject_id" => user["id"]}}, nil}
    }
    |> SalixAgent.PolicyDecoder.with_ordinary_defaults()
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

    workspace = Comma.Repo.insert!(struct!(Comma.Data.Workspace, Map.merge(attrs, extra)))

    Comma.Repo.insert!(
      Comma.Data.WorkspaceMembership.changeset(%Comma.Data.WorkspaceMembership{}, %{
        workspace_id: workspace.id,
        user_id: user["id"],
        role: "owner",
        status: "active"
      })
    )

    workspace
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

    SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
      agent_id: Ids.new_agent_id(group),
      group_id: group
    })
  end

  defp drive_file_url(group_id, path, expected_etag \\ nil) do
    params =
      if expected_etag,
        do: %{"path" => path, "expected_etag" => expected_etag},
        else: %{"path" => path}

    "/v1/comma/groups/#{group_id}/drive/file?" <> URI.encode_query(params)
  end

  defp http_call(opts, method, path, token, body \\ nil, content_type \\ nil) do
    conn =
      if is_nil(body),
        do: conn(method, path),
        else: conn(method, path, body)

    conn = put_req_header(conn, "authorization", "Bearer #{token}")

    conn =
      if content_type,
        do: put_req_header(conn, "content-type", content_type),
        else: conn

    CommaWeb.Router.call(conn, opts)
  end

  defp json_resp(conn, status) do
    assert conn.status == status, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
