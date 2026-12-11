defmodule CommaWeb.Coding.KeepaliveEndpointsTest do
  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.{CodingSandboxes, Ids}
  alias SalixWeb.CodingSandboxes.Keepalive

  defmodule QuietMetering do
    @moduledoc false
    def meter_vm_interval(_attrs), do: {:ok, :metered}
  end

  defmodule RefusingAuthorization do
    @moduledoc false
    def authorize_vm(_attrs) do
      {:error,
       {:billing_unavailable,
        %{reason: "insufficient_credits", exhaustion_scope: :team_member_cap}}}
    end
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    prev_meter = SystemsRuntime.get_env(:salix_web, :vm_metering_mod)
    prev_auth = SystemsRuntime.get_env(:salix_web, :vm_authorization_mod)
    SystemsRuntime.put_env(:salix_web, :vm_metering_mod, QuietMetering)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, SalixWeb.VMAuthorization.Noop)

    on_exit(fn ->
      restore_env(:vm_metering_mod, prev_meter)
      restore_env(:vm_authorization_mod, prev_auth)
      CommaWeb.TestRepoSandbox.stop_owner(owner)
    end)

    %{}
  end

  test "Team Workspace manager toggles, renews, and releases task keepalive with quota", ctx do
    {owner, owner_session} = user!()
    {viewer, viewer_session} = user!()
    ws = workspace!(owner, kind: "team")
    member!(ws, viewer, "viewer")
    {:ok, _} = Keepalive.put_limit(ws.org_salix_tenant_id, 2)

    task_id = create_coding_task!(ws, owner["id"])

    assert %{
             status: 200,
             body: %{
               "active" => false,
               "eligible" => true,
               "quota" => %{"limit" => 2, "occupied" => 0}
             }
           } = get(coding_base(ctx, ws) <> "/sandbox/keepalive", owner_session)

    # Viewer sees eligible: false, quota: nil and is refused writes.
    assert %{
             status: 200,
             body: %{"eligible" => false, "quota" => nil}
           } = get(coding_base(ctx, ws) <> "/sandbox/keepalive", viewer_session)

    assert %{status: 403, body: %{"error" => "forbidden"}} =
             put(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", viewer_session, %{
               "days" => 7
             })

    assert %{status: 403, body: %{"error" => "forbidden"}} =
             delete(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", viewer_session)

    # Invalid days rejected.
    assert %{status: 400, body: %{"error" => "invalid_days"}} =
             put(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", owner_session, %{
               "days" => 31
             })

    # Grant default 7 days (omitted days).
    assert %{
             status: 200,
             body: %{
               "keepalive_until" => until_7d,
               "quota" => %{"limit" => 2, "occupied" => 1}
             }
           } = put(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", owner_session, %{})

    assert is_binary(until_7d)

    # Task-level GET reads this task's exact lease and sandbox_kind.
    assert %{
             status: 200,
             body: %{
               "active" => true,
               "keepalive_until" => ^until_7d,
               "sandbox_kind" => "member_coding_sandbox",
               "eligible" => true,
               "quota" => %{"limit" => 2, "occupied" => 1}
             }
           } = get(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", owner_session)

    # A second task on the same shared sandbox shows active: false, keepalive_until: nil.
    other_shared_task_id = create_coding_task!(ws, owner["id"])

    assert %{
             status: 200,
             body: %{
               "active" => false,
               "keepalive_until" => nil,
               "sandbox_kind" => "member_coding_sandbox"
             }
           } =
             get(
               coding_base(ctx, ws) <> "/tasks/#{other_shared_task_id}/keepalive",
               owner_session
             )

    # Renew for 30 days.
    assert %{
             status: 200,
             body: %{
               "keepalive_until" => until_30d,
               "quota" => %{"limit" => 2, "occupied" => 1}
             }
           } =
             put(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", owner_session, %{
               "days" => 30
             })

    assert until_30d > until_7d

    # Release task keepalive.
    assert %{
             status: 200,
             body: %{
               "keepalive_until" => nil,
               "quota" => %{"limit" => 2, "occupied" => 0}
             }
           } = delete(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", owner_session)

    # POST /sandbox/keepalive/release includes eligible & quota context.
    assert %{
             status: 200,
             body: %{
               "active" => false,
               "released" => 0,
               "eligible" => true,
               "quota" => %{"limit" => 2, "occupied" => 0}
             }
           } = post(coding_base(ctx, ws) <> "/sandbox/keepalive/release", owner_session, %{})
  end

  test "Team Workspace isolated coding_sandbox supports GET/PUT/DELETE and maps billing_unavailable to 402",
       ctx do
    {owner, owner_session} = user!()
    ws = workspace!(owner, kind: "team")
    {:ok, _} = Keepalive.put_limit(ws.org_salix_tenant_id, 2)

    isolated_task_id = create_coding_task!(ws, nil)

    assert %{
             status: 200,
             body: %{
               "active" => false,
               "keepalive_until" => nil,
               "sandbox_kind" => "coding_sandbox",
               "eligible" => true,
               "quota" => %{"limit" => 2, "occupied" => 0}
             }
           } = get(coding_base(ctx, ws) <> "/tasks/#{isolated_task_id}/keepalive", owner_session)

    assert %{
             status: 200,
             body: %{
               "keepalive_until" => until_iso,
               "quota" => %{"limit" => 2, "occupied" => 1}
             }
           } =
             put(coding_base(ctx, ws) <> "/tasks/#{isolated_task_id}/keepalive", owner_session, %{
               "days" => 7
             })

    assert %{
             status: 200,
             body: %{
               "active" => true,
               "keepalive_until" => ^until_iso,
               "sandbox_kind" => "coding_sandbox",
               "quota" => %{"limit" => 2, "occupied" => 1}
             }
           } = get(coding_base(ctx, ws) <> "/tasks/#{isolated_task_id}/keepalive", owner_session)

    assert %{
             status: 200,
             body: %{
               "keepalive_until" => nil,
               "quota" => %{"limit" => 2, "occupied" => 0}
             }
           } =
             delete(
               coding_base(ctx, ws) <> "/tasks/#{isolated_task_id}/keepalive",
               owner_session
             )

    # Billing refusal maps to 402 with exhaustion_scope.
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, RefusingAuthorization)

    assert %{
             status: 402,
             body: %{
               "error" => "billing_unavailable",
               "reason" => "insufficient_credits",
               "exhaustion_scope" => "team_member_cap"
             }
           } =
             put(coding_base(ctx, ws) <> "/tasks/#{isolated_task_id}/keepalive", owner_session, %{
               "days" => 7
             })
  end

  test "pre-12/01 independent-tenant Team Workspace reads and consumes org_salix_tenant_id quota",
       ctx do
    {owner, owner_session} = user!()
    org_tenant = Ids.new_tenant_id()
    ws = workspace!(owner, kind: "team", org_salix_tenant_id: org_tenant)
    {:ok, _} = Keepalive.put_limit(org_tenant, 1)

    task_id = create_coding_task!(ws, owner["id"])

    assert %{
             status: 200,
             body: %{"eligible" => true, "quota" => %{"limit" => 1, "occupied" => 0}}
           } = get(coding_base(ctx, ws) <> "/sandbox/keepalive", owner_session)

    assert %{
             status: 200,
             body: %{"quota" => %{"limit" => 1, "occupied" => 1}}
           } =
             put(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", owner_session, %{
               "days" => 1
             })
  end

  test "Guest workspaces are ineligible and refused; Personal workspaces require admin-granted seats",
       ctx do
    {owner, owner_session} = user!()

    guest_ws = workspace!(owner, kind: "guest")
    guest_task_id = create_coding_task!(guest_ws, owner["id"])

    assert %{
             status: 200,
             body: %{"eligible" => false, "quota" => nil}
           } = get(coding_base(ctx, guest_ws) <> "/sandbox/keepalive", owner_session)

    assert %{status: 403, body: %{"error" => "keepalive_enterprise_only"}} =
             put(
               coding_base(ctx, guest_ws) <> "/tasks/#{guest_task_id}/keepalive",
               owner_session,
               %{
                 "days" => 7
               }
             )

    # Personal standard workspace defaults to limit 0: hidden in UI (eligible: false) and refused on grant.
    personal_ws = workspace!(owner, kind: "standard")
    personal_task_id = create_coding_task!(personal_ws, owner["id"])

    assert %{
             status: 200,
             body: %{
               "eligible" => false,
               "quota" => nil,
               "member_cap_credits" => nil,
               "member_remaining_credits" => nil
             }
           } = get(coding_base(ctx, personal_ws) <> "/sandbox/keepalive", owner_session)

    assert %{status: 409, body: %{"error" => "keepalive_limit_reached", "limit" => 0}} =
             put(
               coding_base(ctx, personal_ws) <> "/tasks/#{personal_task_id}/keepalive",
               owner_session,
               %{"days" => 7}
             )

    # Once an admin grants seats on the personal workspace's tenant, it becomes eligible and works.
    {:ok, _} = Keepalive.put_limit(personal_ws.salix_tenant_id, 1)

    assert %{
             status: 200,
             body: %{
               "eligible" => true,
               "quota" => %{"limit" => 1, "occupied" => 0},
               "member_cap_credits" => nil,
               "member_remaining_credits" => nil
             }
           } = get(coding_base(ctx, personal_ws) <> "/sandbox/keepalive", owner_session)

    assert %{
             status: 200,
             body: %{
               "keepalive_until" => until_iso,
               "quota" => %{"limit" => 1, "occupied" => 1}
             }
           } =
             put(
               coding_base(ctx, personal_ws) <> "/tasks/#{personal_task_id}/keepalive",
               owner_session,
               %{"days" => 7}
             )

    assert is_binary(until_iso)

    # Lowering limit back to 0 while occupied keeps it visible so the user can release, but blocks renewal.
    {:ok, _} = Keepalive.put_limit(personal_ws.salix_tenant_id, 0)

    assert %{
             status: 200,
             body: %{
               "active" => true,
               "eligible" => true,
               "quota" => %{"limit" => 0, "occupied" => 1}
             }
           } = get(coding_base(ctx, personal_ws) <> "/sandbox/keepalive", owner_session)

    assert %{status: 409, body: %{"error" => "keepalive_limit_reached", "limit" => 0}} =
             put(
               coding_base(ctx, personal_ws) <> "/tasks/#{personal_task_id}/keepalive",
               owner_session,
               %{"days" => 14}
             )

    assert %{
             status: 200,
             body: %{"keepalive_until" => nil, "quota" => %{"limit" => 0, "occupied" => 0}}
           } =
             delete(
               coding_base(ctx, personal_ws) <> "/tasks/#{personal_task_id}/keepalive",
               owner_session
             )

    # Once released with limit 0, UI hides it again.
    assert %{
             status: 200,
             body: %{"active" => false, "eligible" => false, "quota" => nil}
           } = get(coding_base(ctx, personal_ws) <> "/sandbox/keepalive", owner_session)
  end

  test "returns keepalive_limit_reached when limit is 0 or full, and 404 for cross-group task",
       ctx do
    {owner, owner_session} = user!()
    ws = workspace!(owner, kind: "team")
    other_ws = workspace!(owner, kind: "team")
    {:ok, _} = Keepalive.put_limit(ws.org_salix_tenant_id, 0)

    task_id = create_coding_task!(ws, owner["id"])
    other_task_id = create_coding_task!(other_ws, owner["id"])

    assert %{status: 409, body: %{"error" => "keepalive_limit_reached", "limit" => 0}} =
             put(coding_base(ctx, ws) <> "/tasks/#{task_id}/keepalive", owner_session, %{
               "days" => 7
             })

    assert %{status: 404, body: %{"error" => "not_found"}} =
             put(coding_base(ctx, ws) <> "/tasks/#{other_task_id}/keepalive", owner_session, %{
               "days" => 7
             })

    assert %{status: 404, body: %{"error" => "not_found"}} =
             delete(coding_base(ctx, ws) <> "/tasks/#{other_task_id}/keepalive", owner_session)
  end

  defp coding_base(_ctx, ws), do: "/v1/comma/workspaces/#{ws.id}/coding"

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_web, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_web, key, value)

  defp user! do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "keepalive-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "ios", client_platform: "ios")

    {user, session}
  end

  defp workspace!(user, opts) do
    kind = Keyword.fetch!(opts, :kind)
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Acme Keepalive"})

    {:ok, group} =
      Salix.Control.Groups.create(
        %{"name" => "Acme Group", "billing_owner" => %{"billing_account_id" => "ba_team_ws_1"}},
        tenant["tenant_id"]
      )

    org_id =
      if kind == "team",
        do: "org_ka_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        else: nil

    org_tenant =
      if kind == "team",
        do: Keyword.get(opts, :org_salix_tenant_id, tenant["tenant_id"]),
        else: nil

    worker_agent_id =
      if kind == "guest", do: nil, else: Ids.new_agent_id(group["group_id"])

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_ka_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant["tenant_id"],
        salix_group_id: group["group_id"],
        org_id: org_id,
        org_salix_tenant_id: org_tenant,
        group_generation: "ka-test",
        salix_router_agent_id: Ids.new_agent_id(group["group_id"]),
        salix_worker_agent_id: worker_agent_id,
        billing_owner_id: "ka-test",
        kind: kind,
        name: "Acme Workspace",
        status: "active"
      })

    member!(workspace, user, "owner")
    workspace
  end

  defp member!(workspace, user, role) do
    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: role,
      status: "active"
    })
  end

  defp create_coding_task!(workspace, member_user_id) do
    task_id = Ids.new_conversation_id()

    sandbox_attrs =
      %{
        tenant_id: workspace.salix_tenant_id,
        group_id: workspace.salix_group_id,
        conversation_id: task_id,
        workspace: "comma:" <> workspace.salix_group_id
      }
      |> then(fn attrs ->
        if is_binary(member_user_id),
          do: Map.put(attrs, :member_user_id, member_user_id),
          else: attrs
      end)

    {:ok, workload} = CodingSandboxes.create(sandbox_attrs)

    {:ok, seed} =
      SalixIM.ConversationSeedInput.prepare(workspace.salix_group_id, task_id, %{
        "messages" => [],
        "conversation" => %{
          "kind" => "agent_task",
          "runs_on" => %{"kind" => "sandbox", "device_id" => workload.spec["device_id"]},
          "owner_user_id" => member_user_id || workspace.owner_user_id,
          "participants" => []
        }
      })

    {:ok, _} =
      SalixIM.ConversationServer.seed_group_conversation_transcript(
        workspace.salix_group_id,
        task_id,
        seed
      )

    {:ok, _} =
      CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "sandbox" => "ka-machine"})}
      end)

    task_id
  end

  defp auth(session), do: [{"authorization", "Bearer " <> session["token"]}]

  defp get(url, session),
    do:
      CommaWeb.TestSupport.RouterClient.request!(:get, url, headers: auth(session), retry: false)

  defp post(url, session, body),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :post,
        url,
        json: body,
        headers: auth(session),
        retry: false
      )

  defp put(url, session, body),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :put,
        url,
        json: body,
        headers: auth(session),
        retry: false
      )

  defp delete(url, session),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :delete,
        url,
        headers: auth(session),
        retry: false
      )
end
