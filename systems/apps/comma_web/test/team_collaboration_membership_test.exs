defmodule CommaWeb.TeamCollaborationMembershipTest do
  use Comma.DataCase, async: false
  use Oban.Testing, repo: Comma.Repo

  import Plug.Conn
  import Plug.Test

  @moduletag :capture_log

  alias BillingCore.{Credits, TeamWorkspacePools}
  alias Comma.Data.{CollaborationInviteSend, TaskCollaborator, Workspace}
  alias Comma.{Accounts, Collaborations, TaskRequests, TeamWorkspaces}
  alias Comma.Workers.{CollaborationInvite, CollaborationPush}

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
            {:comma_core, :salix_client},
            {:comma_core, :apns},
            {:salix_agent, :agent_management_ports}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)
    SalixAgent.TestSupport.configure_platform_models!()

    # Device pushes are configured, so an invite queues one.
    {_, pem} = JOSE.JWK.to_pem(JOSE.JWK.generate_key({:ec, "P-256"}))

    SystemsRuntime.put_env(:comma_core, :apns,
      profiles: %{
        "sandbox" => [
          team_id: "TESTTEAM",
          key_id: "TESTKEY",
          private_key: pem,
          allowed_bundle_ids: ["surf.comma.ios"]
        ]
      }
    )

    {:ok, key} =
      SalixAgent.AccountPool.create(SalixAgent.AccountPool.platform_tenant(), %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-team-members-0123456789"
      })

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [
        key["id"]
      ])

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    :ok
  end

  test "a Team Workspace's Task together takes people after it starts, and they read all of it" do
    org_id = "7c0d8f5e-1b1a-4c3e-9d55-0a1b2c3d4e31"
    shared_pool!(org_id, 100_000)

    assert {:ok, %{"tenant_id" => tenant_id}} =
             Salix.Control.Tenants.create(%{"name" => "Team", "product" => "cft"})

    host = host!(org_id, tenant_id)
    [first | _] = started_with = for n <- 1..8, do: colleague!("start-#{n}", org_id, host)
    late = colleague!("late", org_id, host)
    base = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    # A Team Workspace's Task starts with more than seven people.
    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      call(host, :post, base, %{
        "people" => Enum.map(started_with, & &1.user["id"]),
        "content" => "Plan the offsite",
        "client_request_id" => "team-open-1"
      })
      |> json(201)

    members = "#{base}/#{task_id}/members"
    task_path = "/v1/comma/collaborations/#{group_id}/#{task_id}"

    # One who started with it joins, writes and adds a file, before anyone else is added.
    join!(first, first.workspace_id)

    call(first, :post, "#{task_path}/messages", %{
      "content" => "Venue shortlist: Kyoto, Nara",
      "client_request_id" => "before-late"
    })
    |> json(202)

    %{"path" => file} =
      first
      |> conn_for(:post, "#{task_path}/files?name=budget.txt", "budget 280k")
      |> put_req_header("content-type", "application/octet-stream")
      |> route()
      |> json(201)

    assert %{"membership" => %{"open" => true, "limit" => 50, "count" => 8}} =
             call(host, :get, members) |> json(200)

    # The host adds a colleague. Nobody but the host adds, and only to a Task
    # of this Workspace.
    call(first, :post, members, %{"people" => [late.user["id"]]}) |> json(403)

    call(host, :post, "#{base}/no-such-task/members", %{"people" => [late.user["id"]]})
    |> json(404)

    assert %{"data" => data, "membership" => %{"open" => true, "limit" => 50, "count" => 9}} =
             call(host, :post, members, %{"people" => [late.user["id"]]}) |> json(200)

    assert Enum.any?(data, &(&1["person"]["id"] == late.user["id"] and &1["status"] == "invited"))

    # Adding them again changes nothing.
    call(host, :post, members, %{"people" => [late.user["id"]]}) |> json(200)
    assert [late_row] = rows_of(task_id, late.user["id"])
    assert late_row.open_membership

    # They are invited as at the start: email and device push.
    assert [_] = jobs(CollaborationInvite, "collaborator_id", late_row.id)
    assert [_] = jobs(CollaborationPush, "id", late_row.id)

    assert %{"data" => [%{"member_count" => 9}]} =
             call(late, :get, "/v1/comma/collaborations?workspace_id=#{late.workspace_id}")
             |> json(200)

    # Once they join, they read what was written and added before they joined.
    # No line says so yet: released clients would draw it as an empty row.
    call(late, :get, task_path) |> json(404)
    join!(late, late.workspace_id)

    assert inspect(call(late, :get, task_path) |> json(200)) =~ "Venue shortlist: Kyoto, Nara"

    assert %{status: 200, resp_body: "budget 280k"} =
             call(late, :get, "#{task_path}/files?path=#{URI.encode_www_form(file)}")

    assert member_changes(group_id, task_id) == []

    # The host's Task list shows its people as they are now: 8 faces of 10.
    home = host.workspace["default_group_id"]

    together = fn ->
      %{"data" => tasks} = call(host, :get, "/v1/comma/groups/#{home}/conversations") |> json(200)
      task = Enum.find(tasks, &(&1["id"] == task_id))
      {task["together"], task["together_count"]}
    end

    assert {[host_id | _] = faces, 10} = together.()
    assert host_id == host.user["id"] and length(faces) == 8
    refute late.user["id"] in faces

    for person <- Enum.slice(started_with, 1..2) do
      call(host, :delete, "#{members}/#{person.user["id"]}") |> json(200)
    end

    assert {faces, 8} = together.()
    assert late.user["id"] in faces

    # Someone who left is invited again on the same row, sent the invite
    # again and counted toward the host's invite sends; leaving again is said again.
    sends = Repo.aggregate(CollaborationInviteSend, :count)
    call(late, :post, "/v1/comma/collaborations/#{late_row.id}/leave") |> json(200)
    call(late, :get, task_path) |> json(404)
    call(host, :post, members, %{"people" => [late.user["id"]]}) |> json(200)

    assert [%TaskCollaborator{id: id, status: "invited", decided_at: nil}] =
             rows_of(task_id, late.user["id"])

    assert id == late_row.id
    assert Repo.aggregate(CollaborationInviteSend, :count) == sends + 1
    assert [_, _] = jobs(CollaborationInvite, "collaborator_id", late_row.id)
    assert [_, _] = jobs(CollaborationPush, "id", late_row.id)

    join!(late, late.workspace_id)
    call(late, :post, "/v1/comma/collaborations/#{late_row.id}/leave") |> json(200)
    late_id = late.user["id"]

    assert for({^late_id, status} <- member_changes(group_id, task_id), do: status) ==
             ["left", "left"]

    call(host, :post, members, %{"people" => [late.user["id"]]}) |> json(200)
    join!(late, late.workspace_id)

    # Someone declined or removed is invited again too.
    removed = Enum.at(started_with, 1)
    declined = Enum.at(started_with, 3)
    [declined_row] = rows_of(task_id, declined.user["id"])
    call(declined, :post, "/v1/comma/collaborations/#{declined_row.id}/decline") |> json(200)

    call(host, :post, members, %{"people" => [removed.user["id"], declined.user["id"]]})
    |> json(200)

    for person <- [removed, declined],
        do: assert([%{status: "invited", decided_at: nil}] = rows_of(task_id, person.user["id"]))

    # Refused whole: someone not among the host's People, a colleague whose
    # Team Workspace is not active, more than 20 at once, or no one.
    stranger = colleague!("stranger", org_id, nil)
    suspended = colleague!("suspended", org_id, host)

    Repo.update_all(from(w in Workspace, where: w.id == ^suspended.workspace_id),
      set: [status: "suspended"]
    )

    eligible = colleague!("eligible", org_id, host)

    for people <- [
          [eligible.user["id"], stranger.user["id"]],
          [eligible.user["id"], suspended.user["id"]],
          for(n <- 1..21, do: "usr_#{n}"),
          []
        ] do
      call(host, :post, members, %{"people" => people}) |> json(400)
    end

    assert rows_of(task_id, eligible.user["id"]) == []

    # At most 50 invited and active people besides the host.
    seated =
      Repo.aggregate(
        from(c in TaskCollaborator,
          where: c.conversation_id == ^task_id and c.status in ["invited", "active"]
        ),
        :count
      )

    fill!(host, task_id, 49 - seated)
    other = colleague!("other", org_id, host)

    assert %{"error" => "member_limit_reached", "limit" => 50} =
             call(host, :post, members, %{"people" => [eligible.user["id"], other.user["id"]]})
             |> json(409)

    assert %{"membership" => %{"count" => 50}} =
             call(host, :post, members, %{"people" => [eligible.user["id"]]}) |> json(200)

    # Someone whose Team Workspace is no longer active cannot join with the
    # invite they hold.
    Repo.update_all(from(w in Workspace, where: w.id == ^eligible.workspace_id),
      set: [status: "suspended"]
    )

    [eligible_row] = rows_of(task_id, eligible.user["id"])
    call(eligible, :post, "/v1/comma/collaborations/#{eligible_row.id}/accept") |> json(403)
    assert [%{status: "invited"}] = rows_of(task_id, eligible.user["id"])
    call(eligible, :get, task_path) |> json(404)

    assert %{"error" => "member_limit_reached", "limit" => 50} =
             call(host, :post, members, %{"people" => [other.user["id"]]}) |> json(409)

    # A done Task still takes people; a cancelled one takes none.
    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    set_status!(host, host_task, "completed")
    call(host, :delete, "#{members}/#{eligible.user["id"]}") |> json(200)
    call(host, :post, members, %{"people" => [other.user["id"]]}) |> json(200)

    # Its status is told to each active member (not to the host, who marked
    # it done), one job per person, and only once per status version.
    perform_status_notices!(group_id, task_id)
    tells = jobs(CommaWeb.CollaborationNotice, "op", "tell")

    active =
      Repo.aggregate(
        from(c in TaskCollaborator,
          where: c.conversation_id == ^task_id and c.status == "active"
        ),
        :count
      )

    assert length(tells) == active and active > 40
    perform_status_notices!(group_id, task_id)
    assert length(jobs(CommaWeb.CollaborationNotice, "op", "tell")) == active

    # A member who leaves the org is taken out of it and reads it no more.
    :ok =
      TeamWorkspaces.suspend_member_workspace(%{
        org_id: org_id,
        bft_user_id: late.user["id"],
        workspace_id: late.workspace_id,
        binding_id: late.user["id"],
        binding_version: 2
      })

    assert [%{status: "removed"}] = rows_of(task_id, late.user["id"])
    call(late, :get, task_path) |> json(404)

    # A cancelled or archived Task takes no one.
    call(host, :delete, "#{members}/#{other.user["id"]}") |> json(200)
    %{"updated_at" => version} = call(host, :get, host_task) |> json(200)
    call(host, :post, "#{host_task}/archive", %{"expected_updated_at" => version}) |> json(200)

    assert %{"error" => "task_closed"} =
             call(host, :post, members, %{"people" => [other.user["id"]]}) |> json(409)

    assert [%{status: "removed"}] = rows_of(task_id, other.user["id"])
  end

  test "a personal Workspace's Task, and a Team Task from before, keep the members they started with" do
    {:ok, user} = Accounts.create_user(%{"email" => "fixed-host-#{unique()}@example.com"})
    personal = create_ready_workspace!(user["id"], %{"name" => "Fixed"})
    {:ok, session} = Accounts.create_session(user["id"], [])
    host = %{user: user, token: session["token"], workspace: personal}
    base = "/v1/comma/workspaces/#{personal["id"]}/collaborations"

    # At most seven people.
    assert %{"error" => "at most 7 people"} =
             call(host, :post, base, %{
               "people" => for(n <- 1..8, do: "usr_fixed_#{n}"),
               "content" => "Plan",
               "client_request_id" => "fixed-8"
             })
             |> json(400)

    {:ok, member} = Accounts.create_user(%{"email" => "fixed-member-#{unique()}@example.com"})
    seat!(personal["id"], user["id"], member["id"], "cnv_fixed_personal", false)

    assert %{"membership" => %{"open" => false, "limit" => 7, "count" => 1}} =
             call(host, :get, "#{base}/cnv_fixed_personal/members") |> json(200)

    assert %{"error" => "members_fixed"} =
             call(host, :post, "#{base}/cnv_fixed_personal/members", %{"people" => ["usr_x"]})
             |> json(409)

    # A Team Workspace's Task started before open membership is fixed too.
    org_id = "7c0d8f5e-1b1a-4c3e-9d55-0a1b2c3d4e32"

    {:ok, %{"tenant_id" => tenant_id}} =
      Salix.Control.Tenants.create(%{"name" => "T", "product" => "cft"})

    shared_pool!(org_id, 1_000)
    team = host!(org_id, tenant_id)
    colleague = colleague!("old", org_id, team)
    seat!(team.workspace["id"], team.user["id"], colleague.user["id"], "cnv_fixed_team", false)
    team_base = "/v1/comma/workspaces/#{team.workspace["id"]}/collaborations"

    assert %{"error" => "members_fixed"} =
             call(team, :post, "#{team_base}/cnv_fixed_team/members", %{
               "people" => [colleague!("new", org_id, team).user["id"]]
             })
             |> json(409)
  end

  defmodule OpenTask do
    @moduledoc false
    # Salix as `Comma.Collaborations.add_members/5` reads it: every Task open.
    def resolve_workspace_scope(workspace), do: {:ok, workspace}
    def get_group_conversation(_workspace, _id), do: {:ok, %{"status" => "active"}}
  end

  @tag sandbox: false
  test "adds at once never take a Task past 50 people" do
    Ecto.Adapters.SQL.Sandbox.mode(Comma.Repo, :auto)
    SystemsRuntime.put_env(:comma_core, :salix_client, OpenTask)
    org_id = "org_race_#{unique()}"
    host = host_record!(org_id)
    racers = for _ <- 1..8, do: colleague!("race", org_id, host)
    task_id = "cnv_race_#{unique()}"
    fill!(host, task_id, 48)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Comma.Repo, :auto)

      users =
        Repo.all(
          from(c in TaskCollaborator, where: c.conversation_id == ^task_id, select: c.user_id)
        ) ++ [host.user["id"] | Enum.map(racers, & &1.user["id"])]

      Repo.query!("DELETE FROM comma_workspaces WHERE owner_user_id = ANY($1)", [users])
      Repo.query!("DELETE FROM comma_users WHERE id = ANY($1)", [users])
      Ecto.Adapters.SQL.Sandbox.mode(Comma.Repo, :manual)
    end)

    # Eight adds of one person each, at once, to a Task holding 48: two fit.
    adds =
      for person <- racers do
        SystemsRuntime.Task.async(fn ->
          Collaborations.add_members(host.user, %{}, host.workspace["id"], task_id, %{
            "people" => [person.user["id"]]
          })
        end)
      end

    results = SystemsRuntime.Task.await_many(adds, :infinity)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 2
    assert Enum.count(results, &(&1 == {:error, {:member_limit_reached, 50}})) == 6

    assert Repo.aggregate(
             from(c in TaskCollaborator,
               where: c.conversation_id == ^task_id and c.status in ["invited", "active"]
             ),
             :count
           ) == 50
  end

  # Helpers

  defp join!(person, workspace_id) do
    %{"data" => invites} =
      call(person, :get, "/v1/comma/collaborations?workspace_id=#{workspace_id}") |> json(200)

    for %{"id" => id, "status" => "invited"} <- invites,
        do: call(person, :post, "/v1/comma/collaborations/#{id}/accept") |> json(200)
  end

  defp set_status!(host, host_task, status) do
    %{"updated_at" => version} = call(host, :get, host_task) |> json(200)

    call(host, :post, "#{host_task}/status", %{
      "status" => status,
      "expected_updated_at" => version
    })
    |> json(200)
  end

  defp perform_status_notices!(group_id, task_id) do
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)

    args = %{
      "op" => "status",
      "group_id" => group_id,
      "task_id" => task_id,
      "status" => task["status"],
      "version" => task["provider_status_version"] || 0
    }

    assert :ok = perform_job(CommaWeb.CollaborationNotice, args)
  end

  defp rows_of(task_id, user_id),
    do:
      Repo.all(
        from(c in TaskCollaborator,
          where: c.conversation_id == ^task_id and c.user_id == ^user_id
        )
      )

  defp jobs(worker, key, value),
    do: for(job <- all_enqueued(worker: worker), job.args[key] == value, do: job)

  defp member_changes(group_id, task_id) do
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    for %{
          "kind" => "app_event",
          "metadata" => %{"event_type" => "collaboration.member_changed", "member" => member}
        } <- messages,
        do: {member["user_id"], member["status"]}
  end

  # `count` members with accounts who joined, seated directly.
  defp fill!(host, task_id, count) when count > 0 do
    for _ <- 1..count do
      {:ok, user} = Accounts.create_user(%{"email" => "seat-#{unique()}@example.com"})
      seat!(host.workspace["id"], host.user["id"], user["id"], task_id, true, "active")
    end
  end

  defp fill!(_host, _task_id, _count), do: :ok

  defp seat!(workspace_id, host_id, user_id, task_id, open?, status \\ "invited") do
    now = SystemsClock.utc_now()

    group =
      case Repo.one(
             from(c in TaskCollaborator,
               where: c.conversation_id == ^task_id,
               select: c.group_id,
               limit: 1
             )
           ) do
        nil -> "grp_" <> task_id
        group -> group
      end

    Repo.insert!(%TaskCollaborator{
      id: "tcb_#{unique()}",
      workspace_id: workspace_id,
      group_id: group,
      conversation_id: task_id,
      title: "Plan",
      host_user_id: host_id,
      user_id: user_id,
      status: status,
      open_membership: open?,
      inserted_at: now,
      updated_at: now
    })
  end

  defp host!(org_id, tenant_id) do
    {:ok, user} = Accounts.create_user(%{"email" => "team-host-#{unique()}@example.com"})

    assert {:ok, workspace} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Team",
               org_salix_tenant_id: tenant_id,
               bft_user_id: user["id"],
               comma_user_id: user["id"],
               binding_id: user["id"],
               binding_version: 1,
               cap_credits: 100_000
             })

    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    {:ok, workspace} = Comma.Workspaces.get(workspace["id"])
    {:ok, session} = Accounts.create_session(user["id"], [])
    %{user: user, workspace: workspace, token: session["token"]}
  end

  # A host Workspace of `org_id` with no Salix behind it.
  defp host_record!(org_id) do
    person = colleague!("race-host", org_id, nil)
    {:ok, workspace} = Comma.Workspaces.get(person.workspace_id)
    Map.put(person, :workspace, workspace)
  end

  # A colleague with an active Team Workspace of `org_id`, among `host`'s
  # People (none when `host` is nil).
  defp colleague!(name, org_id, host) do
    {:ok, user} =
      Accounts.create_user(%{"email" => "#{name}-#{unique()}@example.com", "name" => name})

    {:ok, workspace} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Team",
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: user["id"],
        comma_user_id: user["id"],
        binding_id: user["id"],
        binding_version: 1
      })

    Repo.update_all(from(w in Workspace, where: w.id == ^workspace["id"]),
      set: [status: "active"]
    )

    if host do
      {:ok, _grant} =
        TaskRequests.ensure_org_colleague_grant(
          Repo.get!(Workspace, workspace["id"]),
          host.user["id"]
        )
    end

    {:ok, session} = Accounts.create_session(user["id"], [])
    %{user: user, workspace_id: workspace["id"], token: session["token"]}
  end

  defp shared_pool!(org_id, credits) do
    org_account = TeamWorkspacePools.org_billing_account_id(org_id)
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    window_start = DateTime.add(now, -3600, :second)
    window_end = DateTime.add(now, 30 * 86_400, :second)

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: org_account,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_account, repo: BillingCore.Repo)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      ["tpw_" <> org_id, org_id, pool.pool_billing_account_id, window_start, window_end]
    )

    {:ok, _grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: pool.pool_billing_account_id,
        credits: credits,
        valid_from: window_start,
        expires_at: window_end,
        source_type: "team_workspace_pool",
        source_id: "team-members-" <> org_id,
        source_event_id: "team-members-" <> org_id,
        idempotency_key: "team-members:" <> org_id
      })

    org_account
  end

  defp call(person, method, path, body \\ nil),
    do:
      person
      |> conn_for(method, path, if(body, do: Jason.encode!(body), else: ""))
      |> put_req_header("content-type", "application/json")
      |> route()

  defp conn_for(person, method, path, body),
    do: conn(method, path, body) |> put_req_header("authorization", "Bearer " <> person.token)

  defp route(conn), do: CommaWeb.Router.call(conn, CommaWeb.Router.init([]))

  defp json(conn, status) do
    assert conn.status == status, "expected #{status}, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
