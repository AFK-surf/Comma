defmodule CommaWeb.CollaborationToolsTest do
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo

  @moduletag :capture_log

  alias Comma.Collaborations
  alias Comma.Data.{ProviderUserLink, TaskCollaborator, Workspace}
  alias Comma.Repo
  alias SalixAgent.ToolDisclosure
  alias SalixAgent.Tools.Collaborations, as: CollaborationTools

  @admin_token "test-token"

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :im_provider_mod},
            {:salix_agent, :collaboration_adapter_mod},
            {:comma_core, :salix_client},
            {:comma_web, :api_token}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_web, :api_token, @admin_token)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    SystemsRuntime.put_env(:salix_agent, :collaboration_adapter_mod, CommaWeb.CollaborationTools)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    :ok
  end

  test "Workspace owner lists, accepts, and declines pending collaboration invitations through Router tools" do
    host = person("collab-tool-host", workspace: true)
    invitee = person("collab-tool-invitee", workspace: true)
    linked!(host, invitee)
    grant_credits!(host.workspace)

    # Create two pending invites from host to invitee.
    invite1 = create_collaboration!(host, [invitee.user["id"]], "ct-1")
    invite2 = create_collaboration!(host, [invitee.user["id"]], "ct-2")

    ctx = owner_ctx(invitee.workspace, invitee.user["id"])

    # List pending invites.
    listed = CollaborationTools.list(%{"status" => "invited"}, ctx) |> Jason.decode!()
    assert listed["status"] == "ok"
    assert listed["count"] == 2

    by_task = Map.new(listed["collaborations"], &{&1["task_id"], &1})
    item1 = Map.fetch!(by_task, invite1["task"]["id"])
    item2 = Map.fetch!(by_task, invite2["task"]["id"])

    assert item1["status"] == "invited"
    assert item1["host"]["email"] == host.user["email"]
    assert item1["title"] == "Plan the offsite"

    # Subscribe to confirm accept broadcasts live update for Comma Inbox.
    :ok = Collaborations.subscribe(invitee.user)

    accepted =
      CollaborationTools.accept(%{"collaboration_id" => item1["collaboration_id"]}, ctx)
      |> Jason.decode!()

    assert accepted == %{"status" => "active", "collaboration_id" => item1["collaboration_id"]}
    assert_received :collaborations_changed

    # Re-accepting an already-active collaboration reports a clean user_reportable conflict.
    assert {:tool_failure, body, "conflict", "user_reportable", _msg, []} =
             CollaborationTools.accept(%{"collaboration_id" => item1["collaboration_id"]}, ctx)

    assert Jason.decode!(body)["code"] == "conflict"

    # Filtering by status separates active vs invited.
    active_list = CollaborationTools.list(%{"status" => "active"}, ctx) |> Jason.decode!()

    assert Enum.map(active_list["collaborations"], & &1["collaboration_id"]) == [
             item1["collaboration_id"]
           ]

    # Decline the second invite.
    declined =
      CollaborationTools.decline(%{"collaboration_id" => item2["collaboration_id"]}, ctx)
      |> Jason.decode!()

    assert declined == %{"status" => "declined", "collaboration_id" => item2["collaboration_id"]}
    assert_received :collaborations_changed

    # Declining via Router also queues the host Home notification (same as HTTP decline).
    assert Enum.any?(all_enqueued(worker: CommaWeb.CollaborationNotice), fn job ->
             job.args["op"] == "member" and
               job.args["collaborator_id"] == item2["collaboration_id"] and
               job.args["status"] == "declined"
           end)

    # Declined invite no longer appears in list and cannot be accepted.
    after_list = CollaborationTools.list(%{"status" => "invited"}, ctx) |> Jason.decode!()
    assert after_list["count"] == 0

    assert {:tool_failure, _, "conflict", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => item2["collaboration_id"]}, ctx)
  end

  test "email-addressed personal invite can be accepted directly without a prior list call" do
    host = person("email-invite-host", workspace: true)
    invitee = person("email-invite-member", workspace: true)
    now = SystemsClock.utc_now()

    {:ok, row} =
      Repo.insert(%TaskCollaborator{
        id: "tcb_email_direct_1",
        workspace_id: host.workspace["id"],
        group_id: host.workspace["default_group_id"],
        conversation_id: "cnv_email_direct_1",
        title: "Email addressed collab",
        host_user_id: host.user["id"],
        user_id: nil,
        invited_email: String.downcase(invitee.user["email"]),
        status: "invited",
        open_membership: false,
        inserted_at: now,
        updated_at: now
      })

    ctx = owner_ctx(invitee.workspace, invitee.user["id"])

    accepted =
      CollaborationTools.accept(%{"collaboration_id" => row.id}, ctx)
      |> Jason.decode!()

    assert accepted == %{"status" => "active", "collaboration_id" => row.id}

    updated = Repo.get!(TaskCollaborator, row.id)
    assert updated.user_id == invitee.user["id"]
    assert updated.status == "active"
  end

  test "refuses background/proactive wakes, non-owners, and unlinked provider users; allows owner-linked personal provider user" do
    host = person("sec-host", workspace: true)
    owner = person("sec-owner", workspace: true)
    stranger = person("sec-stranger", workspace: true)
    now = SystemsClock.utc_now()

    {:ok, row} =
      Repo.insert(%TaskCollaborator{
        id: "tcb_sec_1",
        workspace_id: host.workspace["id"],
        group_id: host.workspace["default_group_id"],
        conversation_id: "cnv_sec_1",
        title: "Sensitive invite",
        host_user_id: host.user["id"],
        user_id: owner.user["id"],
        status: "invited",
        open_membership: false,
        inserted_at: now,
        updated_at: now
      })

    # Proactive/background wake (no human principal).
    proactive_ctx = %{
      group_id: owner.workspace["default_group_id"],
      acting:
        {:person,
         %{
           "provider" => "internal",
           "source_actor_type" => "system",
           "participant_id" => owner.user["id"]
         }, nil}
    }

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.list(%{}, proactive_ctx)

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => row.id}, proactive_ctx)

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.decline(%{"collaboration_id" => row.id}, proactive_ctx)

    # Real system/proactive reminder shape: {:source, origin, msg_id} carrying the owner's
    # principal_ref (as emitted by conversation_actor.ex for background reminders).
    for non_person_ctx <- [
          %{
            group_id: owner.workspace["default_group_id"],
            acting:
              {:source,
               %{
                 "provider" => "internal",
                 "source_actor_type" => "system",
                 "participant_id" => owner.user["id"],
                 "principal_ref" => %{"subject_id" => owner.user["id"]}
               }, "msg_sys_1"}
          },
          %{
            group_id: owner.workspace["default_group_id"],
            acting: :unnamed
          },
          %{
            group_id: owner.workspace["default_group_id"],
            acting: :none
          }
        ] do
      assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
               CollaborationTools.list(%{}, non_person_ctx)

      assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
               CollaborationTools.accept(%{"collaboration_id" => row.id}, non_person_ctx)

      assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
               CollaborationTools.decline(%{"collaboration_id" => row.id}, non_person_ctx)
    end

    # Non-owner Comma user.
    other_ctx = owner_ctx(owner.workspace, stranger.user["id"])

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.list(%{}, other_ctx)

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => row.id}, other_ctx)

    # Unlinked provider user.
    provider_ctx = %{
      group_id: owner.workspace["default_group_id"],
      acting:
        {:person,
         %{
           "provider" => "slack",
           "source_actor_type" => "provider_user",
           "principal_ref" => %{"connect_id" => "con_collab_1", "subject_id" => "U_OWNER"}
         }, nil}
    }

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.list(%{}, provider_ctx)

    # Linked to stranger -> still rejected.
    insert_provider_link!("con_collab_1", "U_STRANGER", stranger.user["id"])

    stranger_provider_ctx = %{
      group_id: owner.workspace["default_group_id"],
      acting:
        {:person,
         %{
           "provider" => "slack",
           "source_actor_type" => "provider_user",
           "principal_ref" => %{"connect_id" => "con_collab_1", "subject_id" => "U_STRANGER"}
         }, nil}
    }

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => row.id}, stranger_provider_ctx)

    # Linked to workspace owner -> allowed on personal workspace when acting as {:person, ...},
    # but still rejected when the same owner principal_ref arrives on a {:source, ...} background event.
    insert_provider_link!("con_collab_1", "U_OWNER", owner.user["id"])

    provider_source_ctx = %{
      group_id: owner.workspace["default_group_id"],
      acting:
        {:source,
         %{
           "provider" => "slack",
           "source_actor_type" => "system",
           "principal_ref" => %{"connect_id" => "con_collab_1", "subject_id" => "U_OWNER"}
         }, "msg_sys_2"}
    }

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.list(%{}, provider_source_ctx)

    assert {:tool_failure, _, "owner_required", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => row.id}, provider_source_ctx)

    listed = CollaborationTools.list(%{"status" => "invited"}, provider_ctx) |> Jason.decode!()
    assert Enum.map(listed["collaborations"], & &1["collaboration_id"]) == [row.id]

    assert %{"status" => "active"} =
             CollaborationTools.accept(%{"collaboration_id" => row.id}, provider_ctx)
             |> Jason.decode!()
  end

  test "enforces strict domain isolation between Personal Workspace and Team Workspace orgs" do
    host = person("dom-host", workspace: true)
    owner = person("dom-owner", workspace: true)
    now = SystemsClock.utc_now()
    org_a = "11111111-1111-4111-8111-111111111111"
    org_b = "22222222-2222-4222-8222-222222222222"

    {:ok, %{"tenant_id" => tenant_a}} =
      Salix.Control.Tenants.create(%{"name" => "Team A", "product" => "cft"})

    {:ok, %{"tenant_id" => tenant_b}} =
      Salix.Control.Tenants.create(%{"name" => "Team B", "product" => "cft"})

    # Provision two Team Workspaces in org A (host + owner) and one in org B (host).
    team_host_a = insert_team_workspace!(host.user["id"], org_a, tenant_a, "team-host-a")
    team_owner_a = insert_team_workspace!(owner.user["id"], org_a, tenant_a, "team-owner-a")
    team_host_b = insert_team_workspace!(host.user["id"], org_b, tenant_b, "team-host-b")

    {:ok, personal_row} =
      Repo.insert(%TaskCollaborator{
        id: "tcb_dom_personal",
        workspace_id: host.workspace["id"],
        group_id: host.workspace["default_group_id"],
        conversation_id: "cnv_dom_personal",
        title: "Personal task",
        host_user_id: host.user["id"],
        user_id: owner.user["id"],
        status: "invited",
        open_membership: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, team_a_row} =
      Repo.insert(%TaskCollaborator{
        id: "tcb_dom_team_a",
        workspace_id: team_host_a.id,
        group_id: team_host_a.salix_group_id,
        conversation_id: "cnv_dom_team_a",
        title: "Org A task",
        host_user_id: host.user["id"],
        user_id: owner.user["id"],
        status: "invited",
        open_membership: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, team_b_row} =
      Repo.insert(%TaskCollaborator{
        id: "tcb_dom_team_b",
        workspace_id: team_host_b.id,
        group_id: team_host_b.salix_group_id,
        conversation_id: "cnv_dom_team_b",
        title: "Org B task",
        host_user_id: host.user["id"],
        user_id: owner.user["id"],
        status: "invited",
        open_membership: false,
        inserted_at: now,
        updated_at: now
      })

    personal_ctx = owner_ctx(owner.workspace, owner.user["id"])

    team_a_ctx = %{
      group_id: team_owner_a.salix_group_id,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "source_actor_type" => "user",
           "participant_id" => owner.user["id"]
         }, nil}
    }

    # Personal Router only sees personal invite; cannot accept/decline Team invites.
    personal_list = CollaborationTools.list(%{}, personal_ctx) |> Jason.decode!()

    assert Enum.map(personal_list["collaborations"], & &1["collaboration_id"]) == [
             personal_row.id
           ]

    assert {:tool_failure, _, "not_found", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => team_a_row.id}, personal_ctx)

    assert {:tool_failure, _, "not_found", "user_reportable", _, []} =
             CollaborationTools.decline(%{"collaboration_id" => team_a_row.id}, personal_ctx)

    # Team Org A Router only sees Org A invite; cannot accept personal or Org B invites.
    team_a_list = CollaborationTools.list(%{}, team_a_ctx) |> Jason.decode!()
    assert Enum.map(team_a_list["collaborations"], & &1["collaboration_id"]) == [team_a_row.id]

    assert {:tool_failure, _, "not_found", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => personal_row.id}, team_a_ctx)

    assert {:tool_failure, _, "not_found", "user_reportable", _, []} =
             CollaborationTools.accept(%{"collaboration_id" => team_b_row.id}, team_a_ctx)

    # Team Org A Router can accept its own Org A invite.
    assert %{"status" => "active"} =
             CollaborationTools.accept(%{"collaboration_id" => team_a_row.id}, team_a_ctx)
             |> Jason.decode!()
  end

  test "status: invited finds an older pending invite even when 100 newer active collaborations exist" do
    host = person("cap-host", workspace: true)
    invitee = person("cap-invitee", workspace: true)
    older = DateTime.add(SystemsClock.utc_now(), -3600, :second)
    newer = SystemsClock.utc_now()

    {:ok, pending} =
      Repo.insert(%TaskCollaborator{
        id: "tcb_old_pending_1",
        workspace_id: host.workspace["id"],
        group_id: host.workspace["default_group_id"],
        conversation_id: "cnv_old_pending_1",
        title: "Older pending invite",
        host_user_id: host.user["id"],
        user_id: invitee.user["id"],
        status: "invited",
        open_membership: false,
        inserted_at: older,
        updated_at: older
      })

    active_rows =
      for i <- 1..100 do
        %{
          id: "tcb_newer_active_#{String.pad_leading(Integer.to_string(i), 3, "0")}",
          workspace_id: host.workspace["id"],
          group_id: host.workspace["default_group_id"],
          conversation_id: "cnv_newer_active_#{i}",
          title: "Newer active #{i}",
          host_user_id: host.user["id"],
          user_id: invitee.user["id"],
          status: "active",
          open_membership: false,
          inserted_at: newer,
          updated_at: newer
        }
      end

    Repo.insert_all(TaskCollaborator, active_rows)

    ctx = owner_ctx(invitee.workspace, invitee.user["id"])
    invited = CollaborationTools.list(%{"status" => "invited"}, ctx) |> Jason.decode!()

    assert Enum.map(invited["collaborations"], & &1["collaboration_id"]) == [pending.id]
  end

  test "collaboration tools are disclosed only to internal Routers, never Workers" do
    router_tools =
      ToolDisclosure.materialize(
        "router",
        :internal,
        SalixAgent.PolicyDecoder.ordinary_defaults()
      )
      |> Map.fetch!("tools")
      |> MapSet.new(& &1["name"])

    worker_tools =
      ToolDisclosure.materialize(
        "worker",
        :internal,
        SalixAgent.PolicyDecoder.ordinary_defaults()
      )
      |> Map.fetch!("tools")
      |> MapSet.new(& &1["name"])

    for name <- ~w(collaboration.list collaboration.accept collaboration.decline) do
      assert MapSet.member?(router_tools, name)
      refute MapSet.member?(worker_tools, name)
    end
  end

  defp owner_ctx(workspace, user_id) do
    %{
      group_id: workspace["default_group_id"],
      acting:
        {:person,
         %{
           "provider" => "internal",
           "source_actor_type" => "user",
           "participant_id" => user_id
         }, nil}
    }
  end

  defp insert_provider_link!(connect_id, subject_id, user_id) do
    now = SystemsClock.utc_now()

    Repo.insert!(%ProviderUserLink{
      id: "pul_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      provider: "slack",
      connect_id: connect_id,
      subject_id: subject_id,
      user_id: user_id,
      status: "active",
      inserted_at: now,
      updated_at: now
    })
  end

  defp insert_team_workspace!(owner_user_id, org_id, tenant_id, suffix) do
    {:ok, ws} =
      Comma.TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Team #{suffix}",
        org_salix_tenant_id: tenant_id,
        bft_user_id: "#{owner_user_id}_#{suffix}",
        comma_user_id: owner_user_id,
        binding_id: "#{owner_user_id}_#{suffix}",
        binding_version: 1,
        org_model_policy: %{},
        cap_credits: 100
      })

    :ok = CommaWeb.TestConvergence.workspace!(ws["id"])
    Repo.get!(Workspace, ws["id"])
  end

  defp grant_credits!(workspace) do
    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"]
      })

    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: workspace["billing_account_id"],
               credits: 100,
               valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
               expires_at: DateTime.add(SystemsClock.utc_now(), 1, :day),
               source_type: "manual_contract",
               source_id: "collaboration-test",
               source_event_id: workspace["id"],
               idempotency_key: workspace["id"]
             })
  end

  defp create_collaboration!(host, people, request_id) do
    req(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations",
      json: %{
        "people" => people,
        "content" => "Plan the offsite\nVenue, budget and agenda",
        "client_request_id" => request_id
      }
    )
    |> expect_status(201)
  end

  defp linked!(host, member) do
    grants = "/v1/comma/workspaces/#{host.workspace["id"]}/task-request-grants"
    %{"invite_url" => url} = req(host, :post, grants, json: %{}) |> expect_status(201)
    [_, token] = String.split(url, "invite=")
    req(member, :post, "/v1/comma/task-request-invites/#{token}/accept") |> expect_status(200)
  end

  defp person(name, opts) do
    user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{
          "email" => "#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com",
          "name" => name
        }
      )
      |> expect_status(201)

    workspace =
      if opts[:workspace] do
        workspace = create_ready_workspace!(user["id"], %{"name" => name})
        :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
        CommaWeb.TestWorkers.with_default_worker!(workspace)
      end

    session =
      admin_req(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", json: %{})
      |> expect_status(201)

    %{user: user, workspace: workspace, token: session["token"]}
  end

  defp admin_req(method, path, opts),
    do: http([{"authorization", "Bearer " <> @admin_token}], method, path, opts)

  defp req(person, method, path, opts \\ []),
    do: http([{"authorization", "Bearer " <> person.token}], method, path, opts)

  defp http(headers, method, path, opts) do
    CommaWeb.TestSupport.RouterClient.request!(method, path, [headers: headers] ++ opts)
  end

  defp expect_status(resp, status) do
    assert resp.status == status, inspect(resp.body)
    resp.body
  end
end
