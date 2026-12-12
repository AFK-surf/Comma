defmodule CommaWeb.SwarmTaskRequestTest do
  use Comma.DataCase, async: false
  require SystemsRuntime.Proc

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.CommaWeb", "Elixir.Comma", "Elixir.BridgeForTeams"]

  use Oban.Testing, repo: Comma.Repo

  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test, only: [conn: 3]

  alias BridgeForTeams.{Accounts, Agents, Memberships, Orgs, PersonalBridge}

  alias BridgeForTeams.Schema.{
    OrgMemberCommaBinding,
    OrgMembership,
    Organization,
    Project,
    ProjectMembership,
    User
  }

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias Comma.Ports.CmftControl
  alias Comma.Ports.CmftControl.Cache, as: CmftCache
  alias Comma.Stations.Signature
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.SwarmTaskRequests.{Dispatch, Request}

  alias CommaWeb.{
    CmftMcpToken,
    CmftRuntimeEvents,
    Router,
    StationPresence,
    StationSocket,
    SwarmTaskRequestReceipts
  }

  alias Ecto.Adapters.SQL.Sandbox
  alias SalixIM.{ConversationServer, Conversations, RouterConversationInput}
  alias SalixStore.Ids

  defmodule LegacySalix do
    defdelegate get_agent(agent, tenant), to: BridgeForTeams.Salix.Erpc
    defdelegate get_group(group), to: BridgeForTeams.Salix.Erpc

    def create_placed_task_conversation(group, router, attrs, context) do
      send(SystemsRuntime.get_env(:comma_web, :swarm_test_pid), :legacy_create)
      BridgeForTeams.Salix.Erpc.create_placed_task_conversation(group, router, attrs, context)
    end

    def create_placed_task_conversation(group, router, attrs) do
      send(SystemsRuntime.get_env(:comma_web, :swarm_test_pid), :legacy_create)
      BridgeForTeams.Salix.Erpc.create_placed_task_conversation(group, router, attrs)
    end
  end

  defmodule LookupOnlySalix do
    defdelegate lookup_swarm_request_task_conversation(group, id), to: BridgeForTeams.Salix.Erpc
    defdelegate get_group(group), to: BridgeForTeams.Salix.Erpc

    def create_swarm_request_task_conversation(_group, _router, _attrs, _requester) do
      send(SystemsRuntime.get_env(:comma_web, :swarm_test_pid), :recovery_create)
      {:error, :unexpected_create}
    end
  end

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    @impl true
    def create_sandbox(_group_id, name, opts) do
      send(
        SystemsRuntime.get_env(:comma_web, :swarm_test_pid),
        {:l4es_enroll_token, opts[:secrets]["CMFT_ENROLL_TOKEN"]}
      )

      {:ok, %{"name" => name, "state" => "running"}}
    end

    @impl true
    def get_sandbox(_group_id, name), do: {:ok, %{"name" => name, "state" => "running"}}

    @impl true
    def stop_sandbox(_group_id, _name), do: :ok

    @impl true
    def delete_sandbox(_group_id, _name), do: :ok
  end

  # A bound Monoid workspace as `SalixEnv.Registry` and `SalixEnv.Connector` see it.
  defmodule FakeWorkspace do
    def get_device(_tenant, group, device_id) do
      if reads = SystemsRuntime.get_env(:comma_web, :swarm_test_device_reads),
        do: :counters.add(reads, 1, 1)

      case SystemsRuntime.get_env(:comma_web, :swarm_test_devices, %{}) do
        %{^device_id => device} -> {:ok, Map.put(device, "group_id", group)}
        _ -> {:error, :not_found}
      end
    end

    def request(run_id, method, params, opts) do
      send(
        SystemsRuntime.get_env(:comma_web, :swarm_test_pid),
        {:workspace_request, run_id, method, params, opts}
      )

      {:ok, %{"ok" => true, "chat_key" => "chat-" <> params["id"]}}
    end
  end

  # `Comma.Ports.CmftControl` with the request binding unreadable on demand.
  defmodule FlakyControl do
    defdelegate thread_affinity(key, project), to: Comma.Ports.CmftControl
    defdelegate claim_request_thread(key, project, group, attrs), to: Comma.Ports.CmftControl

    def eligible_station_ids(project, opts) do
      if SystemsRuntime.get_env(:comma_web, :swarm_test_profiles_down),
        do: {:error, :profiles_unavailable},
        else: Comma.Ports.CmftControl.eligible_station_ids(project, opts)
    end

    def swarm_request_binding(project, key) do
      if SystemsRuntime.get_env(:comma_web, :swarm_test_binding_down),
        do: {:error, :cft_unavailable},
        else: Comma.Ports.CmftControl.swarm_request_binding(project, key)
    end
  end

  # A sender whose read of the thread's machine is stale: it saw none.
  defmodule StaleAffinityControl do
    def thread_affinity(_key, _project), do: {:ok, nil}
    defdelegate claim_request_thread(key, project, group, attrs), to: Comma.Ports.CmftControl
    defdelegate eligible_station_ids(project, opts), to: Comma.Ports.CmftControl
    defdelegate swarm_request_binding(project, key), to: Comma.Ports.CmftControl
  end

  defmodule LegacyObserver do
    def task_status_changed(_snapshot), do: :ok
  end

  defmodule CaptureTools do
    def targets(ctx), do: capture(:targets, ctx, CommaWeb.TaskRequestTools.targets(ctx))

    def send_request(args, ctx) do
      capture(:send, ctx, CommaWeb.TaskRequestTools.send_request(args, ctx))
    end

    defp capture(name, ctx, result) do
      send(SystemsRuntime.get_env(:comma_web, :swarm_test_pid), {:swarm_tool, name, ctx, result})
      result
    end
  end

  @moduletag :capture_log
  @origin "https://api.comma.test"

  setup tags do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)

    for repo <- [BridgeForTeams.Repo, BillingCore.Repo] do
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)

      on_exit(fn ->
        Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
        if SystemsRuntime.Proc.whereis(repo), do: Ecto.Adapters.SQL.Sandbox.mode(repo, :auto)
      end)
    end

    for {app, key, value} <- [
          {:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc},
          {:comma_core, :salix_client, CommaWeb.SalixClient},
          {:salix_agent, :llm, SalixAgent.LLM.Mock},
          {:bridge_for_teams_core, :salix_client, BridgeForTeams.Salix.Erpc},
          {:bridge_for_teams_core, :personal_link_writes_enabled, true}
        ] do
      previous = SystemsRuntime.get_env(app, key)
      SystemsRuntime.put_env(app, key, value)

      on_exit(fn ->
        if previous == nil,
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, previous)
      end)
    end

    start_supervised!(SalixAgent.LLM.Mock)
    SalixAgent.TestSupport.configure_platform_models!()

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})

    {:ok, project} =
      CanonicalAgentClient.create_provisioned_project(org.id, %{name: "Operations"})

    {:ok, router} = Agents.current_router(project)

    {user, token} =
      if tags[:sandbox] == false do
        Sandbox.unboxed_run(Repo, &quota_account!/0)
      else
        comma_account!()
      end

    {:ok, member} = Accounts.create_user(%{name: "Sender", email: "member-#{uniq()}@example.com"})
    {:ok, membership} = Memberships.put_org_member(org.id, member.id, "member")

    %ProjectMembership{}
    |> ProjectMembership.changeset(%{project_id: project.id, user_id: member.id, role: "user"})
    |> BridgeForTeams.Repo.insert!()

    %{
      org: org,
      project: project,
      router: router,
      user: user,
      token: token,
      member: member,
      membership: membership
    }
  end

  test "personal and Team requests create one bound Task and publish one explicit report", ctx do
    personal = personal_workspace!(ctx)
    team = team_workspace!(ctx)

    for {workspace, source} <- [{personal, "personal_link"}, {team, "team_binding"}] do
      path = path(workspace)

      assert %{"data" => [%{"org_id" => org, "swarms" => [%{"swarm_id" => project}]}]} =
               request(ctx.token, :get, targets_path(workspace), 200)

      assert {org, project} == {ctx.org.id, ctx.project.id}
      :ok = Comma.SwarmTaskRequests.subscribe(ctx.user["id"], workspace["id"])
      input = input(ctx, "submit-once")

      assert %{"id" => "srq_" <> _ = id, "status" => "pending", "task" => nil} =
               request(ctx.token, :post, path, 201, input)

      assert_received {:swarm_task_requests_changed, _}
      assert %{"id" => ^id} = request(ctx.token, :post, path, 201, input)

      assert %{"error" => "idempotency_conflict"} =
               request(ctx.token, :post, path, 409, %{input | "title" => "Different"})

      assert [_] = all_enqueued(worker: Dispatch, args: %{"id" => id})
      assert :ok = perform_job(Dispatch, %{"id" => id})
      assert %Request{source_kind: ^source, task_conversation_id: task} = Repo.get!(Request, id)
      expected_origin = if source == "personal_link", do: %{task => ctx.member.id}, else: %{}

      assert {:ok, ^expected_origin} =
               Comma.SwarmTaskRequests.personal_dashboard_origins(ctx.org.id, ctx.project.id, [
                 {id, task}
               ])

      for {org, project, conversation} <- [
            {"00000000-0000-4000-8000-000000000001", ctx.project.id, task},
            {ctx.org.id, "00000000-0000-4000-8000-000000000002", task},
            {ctx.org.id, ctx.project.id, "different-conversation"}
          ] do
        assert {:ok, origins} =
                 Comma.SwarmTaskRequests.personal_dashboard_origins(org, project, [
                   {id, conversation}
                 ])

        assert origins == %{}
      end

      assert :ok = perform_job(Dispatch, %{"id" => id})
      assert Repo.get!(Request, id).task_conversation_id == task

      assert {:ok, %{"source_refs" => %{"task_request_id" => ^id}}} =
               Conversations.get_group_conversation_record(ctx.project.salix_group_id, task)

      report_ctx = finish!(ctx, id, task)

      report = %{
        "request_id" => id,
        "task_id" => task,
        "content" => "Private result for the requester"
      }

      assert {:error, :forbidden} =
               CommaWeb.TaskRequestTools.report(report, %{
                 report_ctx
                 | acting: {:person, nil, nil}
               })

      assert {:error, :forbidden} =
               CommaWeb.TaskRequestTools.report(
                 %{report | "request_id" => "srq_forged"},
                 report_ctx
               )

      assert %{"status" => "reported"} =
               report |> SalixAgent.Tools.TaskRequests.report(report_ctx) |> Jason.decode!()

      assert {:ok, %{"status" => "reported"}} =
               CommaWeb.TaskRequestTools.report(report, report_ctx)

      assert {:error, :already_reported} =
               CommaWeb.TaskRequestTools.report(%{report | "content" => "Different"}, report_ctx)

      assert [_] =
               all_enqueued(
                 worker: SwarmTaskRequestReceipts,
                 args: %{"id" => id, "notify" => true}
               )

      assert :ok = perform_job(SwarmTaskRequestReceipts, %{"id" => id, "notify" => true})

      assert %{
               "report_content" => "Private result for the requester",
               "status" => "completed",
               "task" => nil
             } =
               request(ctx.token, :get, path <> "/" <> id, 200)

      assert %{"data" => [%{"id" => ^id}]} = request(ctx.token, :get, path, 200)

      assert %{no_wake: true, content: notice} =
               router_message!(workspace["default_group_id"], "swarm-request-reported:" <> id)[
                 "agent_input"
               ]

      assert notice =~ id
      assert notice =~ "completed"
      refute notice =~ "Private result for the requester"
    end

    assert %{"data" => []} = request(ctx.token, :get, "/v1/comma/sent-task-requests", 200)
  end

  test "a Team binding does not make targets visible from Personal when the switch is off", ctx do
    personal = personal_workspace!(ctx)
    team = team_workspace!(ctx)
    set_handoff!(ctx, false)

    assert %{"data" => []} = request(ctx.token, :get, targets_path(personal), 200)

    assert %{"error" => "forbidden"} =
             request(ctx.token, :post, path(personal), 403, input(ctx, "personal"))

    assert %{"data" => [_]} = request(ctx.token, :get, targets_path(team), 200)
    assert %{"id" => "srq_" <> _} = request(ctx.token, :post, path(team), 201, input(ctx, "team"))
  end

  test "Request their Comma shows a cxo Swarm only to an org owner and a privacy Swarm to nobody",
       ctx do
    personal = personal_workspace!(ctx)

    {:ok, cxo} =
      CanonicalAgentClient.create_provisioned_project(ctx.org.id, %{name: "Board"}, kind: "cxo")

    {:ok, privacy} =
      CanonicalAgentClient.create_provisioned_project(ctx.org.id, %{name: "Private"},
        kind: "privacy"
      )

    target_ids = fn ->
      %{"data" => [%{"swarms" => swarms}]} =
        request(ctx.token, :get, targets_path(personal), 200)

      swarms |> Enum.map(& &1["swarm_id"]) |> Enum.sort()
    end

    {:ok, _} = Memberships.put_org_member(ctx.org.id, ctx.member.id, "admin")
    assert target_ids.() == [ctx.project.id]

    {:ok, _} = Memberships.put_org_member(ctx.org.id, ctx.member.id, "owner")
    assert target_ids.() == Enum.sort([ctx.project.id, cxo.id])

    # Even the owner cannot send work to the privacy Swarm by naming it.
    assert %{"error" => "forbidden"} =
             request(ctx.token, :post, path(personal), 403, %{
               input(ctx, "privacy")
               | "project_id" => privacy.id
             })
  end

  test "a Swarm whose inbound whitelist is on takes requests from an explicit grant, not an org admin",
       ctx do
    personal = personal_workspace!(ctx)

    {:ok, locked} =
      CanonicalAgentClient.create_provisioned_project(ctx.org.id, %{name: "Locked"})

    {:ok, _} =
      Salix.Control.Groups.update(locked.salix_group_id, %{
        "inbound_whitelist" => %{"restricted" => true, "members" => []}
      })

    {:ok, _} = Memberships.put_org_member(ctx.org.id, ctx.member.id, "admin")
    input = %{input(ctx, "locked") | "project_id" => locked.id}

    assert %{"error" => "inbound_whitelist_denied", "code" => "inbound_whitelist_denied"} =
             request(ctx.token, :post, path(personal), 403, input)

    {:ok, _} = Memberships.put_project_member(locked.id, ctx.member.id, "user")
    assert %{"id" => "srq_" <> _} = request(ctx.token, :post, path(personal), 201, input)
  end

  test "requires a full human session and refuses a guest Workspace", ctx do
    personal = personal_workspace!(ctx)
    workspace_id = personal["id"]

    {:ok, support} =
      Comma.Accounts.create_session(ctx.user["id"],
        workspace_id: workspace_id,
        group_id: personal["default_group_id"],
        session_source: "ops_api",
        restricted: true
      )

    request(support["token"], :post, path(personal), 403, input(ctx, "restricted"))
    request(nil, :post, path(personal), 401, input(ctx, "anonymous"))

    assert {1, _} =
             from(w in Comma.Data.Workspace, where: w.id == ^workspace_id)
             |> Repo.update_all(set: [kind: "guest"])

    request(ctx.token, :get, targets_path(personal), 403)
    request(ctx.token, :get, path(personal), 403)
    request(ctx.token, :post, path(personal), 403, input(ctx, "guest"))
    assert Repo.aggregate(Request, :count) == 0
  end

  test "caps waiting requests at 10 and the first 24 hours at 20", ctx do
    personal = personal_workspace!(ctx)
    path = path(personal)
    input = fn number -> input(ctx, "budget-#{number}") end

    %{"id" => first_id} = request(ctx.token, :post, path, 201, input.(1))
    seed_request_clones!(first_id, "budget", 2..9)
    request(ctx.token, :post, path, 201, input.(10))

    request(ctx.token, :post, path, 429, input.(11))
    request(ctx.token, :post, path, 201, input.(1))
    Repo.update_all(Request, set: [status: "completed"])
    %{"id" => eleventh_id} = request(ctx.token, :post, path, 201, input.(11))
    seed_request_clones!(eleventh_id, "budget", 12..19)
    request(ctx.token, :post, path, 201, input.(20))
    request(ctx.token, :post, path, 429, input.(21))
    assert Repo.aggregate(Request, :count) == 20
  end

  @tag sandbox: false
  test "two accounts for the same member share the concurrent and daily organization limits",
       ctx do
    Sandbox.unboxed_run(Repo, fn ->
      {team_user, work_token} = quota_account!()
      link_personal!(ctx)
      personal = quota_workspace!(ctx.user, "standard")
      binding = insert_team_binding!(%{ctx | user: team_user})

      team =
        quota_workspace!(team_user, "team", %{
          org_id: ctx.org.id,
          bft_user_id: ctx.member.id,
          binding_id: binding.id,
          binding_version: binding.binding_version
        })

      activate_binding!(binding, team["id"])
      accounts = [{ctx.token, personal}, {work_token, team}]

      %{"id" => team_active_id} =
        request(work_token, :post, path(team), 201, input(ctx, "active-1"))

      %{"id" => personal_active_id} =
        request(ctx.token, :post, path(personal), 201, input(ctx, "active-2"))

      seed_request_clones!(team_active_id, "active", [3, 5, 7, 9])
      seed_request_clones!(personal_active_id, "active", [4, 6, 8])

      related =
        from(r in Request, where: r.org_id == ^ctx.org.id and r.bft_user_id == ^ctx.member.id)

      Repo.update_all(related, set: [status: "running"])
      key = "swarm_task_requests:#{ctx.org.id}:#{ctx.member.id}"

      {:ok, submissions} =
        Repo.transaction(fn ->
          # Hold the member lock until both requests reach it on separate SQL connections.
          Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])

          submissions =
            for {token, workspace} <- accounts do
              SystemsRuntime.Task.async(fn ->
                Sandbox.unboxed_run(Repo, fn ->
                  call(token, :post, path(workspace), input(ctx, "last-slot")).status
                end)
              end)
            end

          settle_until(fn ->
            Repo.query!(
              """
              SELECT count(*) FROM pg_locks
              WHERE locktype = 'advisory' AND NOT granted AND objsubid = 1
                AND (classid::bigint << 32 | objid::bigint) = hashtextextended($1, 0)
              """,
              [key]
            ).rows == [[2]]
          end)

          submissions
        end)

      assert submissions |> Enum.map(&settled_await/1) |> Enum.sort() == [201, 429]

      for {token, workspace} <- accounts do
        request(token, :post, path(workspace), 429, input(ctx, "at-capacity"))
      end

      Repo.update_all(related, set: [status: "completed"])

      %{"id" => team_daily_id} =
        request(work_token, :post, path(team), 201, input(ctx, "daily-11"))

      %{"id" => personal_daily_id} =
        request(ctx.token, :post, path(personal), 201, input(ctx, "daily-12"))

      seed_request_clones!(team_daily_id, "daily", [13, 15, 17, 19])
      seed_request_clones!(personal_daily_id, "daily", [14, 16, 18])
      request(ctx.token, :post, path(personal), 201, input(ctx, "daily-20"))

      for {token, workspace} <- accounts do
        request(token, :post, path(workspace), 429, input(ctx, "over-daily"))
      end

      assert Repo.aggregate(related, :count) == 20

      {:ok, org} = Orgs.create_org(%{name: "Other", slug: "other-#{uniq()}"})

      {:ok, project} =
        CanonicalAgentClient.create_provisioned_project(org.id, %{name: "Other Swarm"})

      {:ok, membership} = Memberships.put_org_member(org.id, ctx.member.id, "admin")
      other = %{ctx | org: org, project: project, membership: membership}
      link_personal!(other)

      assert %{"id" => "srq_" <> _} =
               request(ctx.token, :post, path(personal), 201, input(other, "other-org"))
    end)
  end

  test "a Salix that lacks the Swarm create operation cannot create or charge a Task", ctx do
    personal = personal_workspace!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "new-rpc"))
    group = ctx.project.salix_group_id
    charges_before = organization_charges(ctx.org.billing_account_id)

    override_env(:comma_web, :swarm_test_pid, self())
    override_env(:bridge_for_teams_core, :salix_client, LegacySalix)

    assert {:error, :dispatch_unavailable} = perform_job(Dispatch, %{"id" => id})
    refute_received :legacy_create

    assert {:ok, %{"disposition" => "not_created"}} =
             ConversationServer.lookup_swarm_request_task_conversation(group, id)

    assert %Request{status: "pending", task_conversation_id: nil} = Repo.get!(Request, id)
    assert organization_charges(ctx.org.billing_account_id) == charges_before
  end

  test "a retry binds the already created Task after a lost ACK and revocation", ctx do
    personal = personal_workspace!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "lost-ack"))
    stored = Repo.get!(Request, id)

    assert {:ok, %{"conversation_id" => task}} =
             Comma.Ports.CftBridge.dispatch_swarm_task_request(Map.from_struct(stored))

    assert %Request{status: "pending", task_conversation_id: nil} = Repo.get!(Request, id)
    revoke(ctx, :policy)

    assert :ok = perform_job(Dispatch, %{"id" => id}, attempt: 2)
    assert %Request{status: "queued", task_conversation_id: ^task} = Repo.get!(Request, id)

    report_ctx = finish!(ctx, id, task)

    assert {:error, :forbidden} =
             CommaWeb.TaskRequestTools.report(
               %{"request_id" => id, "task_id" => task, "content" => "Private result"},
               report_ctx
             )

    assert %Request{report_content: nil, reported_at: nil} = Repo.get!(Request, id)

    assert [] =
             all_enqueued(worker: SwarmTaskRequestReceipts, args: %{"id" => id, "notify" => true})
  end

  test "reconciliation recovers a Task after the last dispatch attempt lost Salix", ctx do
    personal = personal_workspace!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "exhausted"))
    stored = Repo.get!(Request, id)

    assert {:ok, %{"conversation_id" => task}} =
             Comma.Ports.CftBridge.dispatch_swarm_task_request(Map.from_struct(stored))

    charges_before = organization_charges(ctx.org.billing_account_id)
    override_env(:bridge_for_teams_core, :salix_client, LegacySalix)

    assert {:error, :dispatch_unavailable} = perform_job(Dispatch, %{"id" => id}, attempt: 8)
    assert %Request{status: "pending", task_conversation_id: nil} = Repo.get!(Request, id)

    assert {1, nil} =
             Repo.update_all(from(j in Oban.Job, where: j.id == ^stored.dispatch_job_id),
               set: [state: "discarded", attempt: 8]
             )

    override_env(:comma_web, :swarm_test_pid, self())
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, LookupOnlySalix)
    reconciliation_due!(id)

    assert %Request{status: status, task_conversation_id: ^task} = Repo.get!(Request, id)
    assert status in ["queued", "running"]
    refute_received :recovery_create
    assert organization_charges(ctx.org.billing_account_id) == charges_before

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, BridgeForTeams.Salix.Erpc)

    %{"id" => first_in_flight_id} =
      request(ctx.token, :post, path(personal), 201, input(ctx, "in-flight-1"))

    seed_request_clones!(first_in_flight_id, "in-flight", 2..8)
    request(ctx.token, :post, path(personal), 201, input(ctx, "in-flight-9"))

    extra = input(ctx, "after-completion")
    request(ctx.token, :post, path(personal), 429, extra)
    finish!(ctx, id, task)

    assert %Request{status: "completed", next_reconcile_at: nil} = Repo.get!(Request, id)
    request(ctx.token, :post, path(personal), 201, extra)
  end

  test "reconciliation delivers an ended Task's report prompt after an old observer acknowledged it",
       ctx do
    personal = personal_workspace!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "missed-terminal"))
    assert :ok = perform_job(Dispatch, %{"id" => id})
    assert %Request{status: "queued", task_conversation_id: task} = Repo.get!(Request, id)
    group = ctx.project.salix_group_id

    previous = SystemsRuntime.get_env(:salix_im, :task_status_observer)
    override_env(:salix_im, :task_status_observer, LegacyObserver)

    assert {:ok, _} =
             ConversationServer.update_group_conversation(group, task, %{"status" => "completed"})

    settle()

    assert [] =
             all_enqueued(worker: SwarmTaskRequestReceipts, args: %{"id" => id, "task" => task})

    assert %Request{status: "queued", reported_at: nil} = Repo.get!(Request, id)
    SystemsRuntime.put_env(:salix_im, :task_status_observer, previous)

    override_env(:comma_core, :comma_to_cft_swarm_requests_enabled, false)
    request(ctx.token, :get, targets_path(personal), 503)
    request(ctx.token, :post, path(personal), 503, input(ctx, "rollout-disabled"))
    reconciliation_due!(id)

    assert %Request{status: "completed", next_reconcile_at: nil} = Repo.get!(Request, id)
    assert :ok = perform_job(SwarmTaskRequestReceipts, %{"reconcile_id" => id})

    %{"agent_input" => %{trusted_origin: origin}} =
      router_message!(group, "swarm-request-report:" <> task)

    assert {:ok, messages} = router_messages(group)

    assert [_] =
             Enum.filter(messages, &(&1["source_message_id"] == "swarm-request-report:" <> task))

    assert {:ok, %{"status" => "reported"}} =
             CommaWeb.TaskRequestTools.report(
               %{"request_id" => id, "task_id" => task, "content" => "Recovered result"},
               %{
                 group_id: group,
                 agent_id: ctx.router.salix_agent_id,
                 acting: {:person, origin, nil}
               }
             )

    assert %{"report_content" => "Recovered result"} =
             request(ctx.token, :get, path(personal) <> "/" <> id, 200)
  end

  test "orphaned reservations release all ten slots and still reconcile a late Task", ctx do
    personal = personal_workspace!(ctx)
    group = ctx.project.salix_group_id
    router = ctx.router.salix_agent_id
    tenant = ctx.org.salix_tenant_id

    assert {:ok, worker} =
             SalixIM.Ports.TaskCreate.task_worker(%{group_id: group, tenant_id: tenant})

    reserves =
      for number <- 1..10 do
        %{"id" => id} =
          request(ctx.token, :post, path(personal), 201, input(ctx, "reserved-#{number}"))

        attrs = %{
          "client_request_id" => "swarm-request:" <> id,
          "title" => "Late Task",
          "source_refs" => %{
            "task_request_id" => id,
            "cft_swarm_request_bft_user_id" => ctx.member.id
          }
        }

        assert {:ok, task, _} =
                 ConversationServer.reserve_task_conversation(group, router, worker, attrs)

        assert {:error, :not_found} = Conversations.get_group_conversation_record(group, task)

        %Request{dispatch_job_id: job} = Repo.get!(Request, id)

        assert {1, nil} =
                 Repo.update_all(from(j in Oban.Job, where: j.id == ^job),
                   set: [state: "discarded", attempt: 8]
                 )

        {id, task, attrs}
      end

    request(ctx.token, :post, path(personal), 429, input(ctx, "at-capacity"))
    charges_before = organization_charges(ctx.org.billing_account_id)
    override_env(:comma_web, :swarm_test_pid, self())
    override_env(:bridge_for_teams_core, :salix_client, LookupOnlySalix)
    reconciliation_due!(Enum.map(reserves, &elem(&1, 0)))

    for {id, task, _attrs} <- reserves do
      assert %Request{
               status: "dispatch_uncertain",
               task_conversation_id: nil,
               next_reconcile_at: %DateTime{}
             } = Repo.get!(Request, id)

      assert {:error, :not_found} = Conversations.get_group_conversation_record(group, task)
    end

    for number <- 1..10 do
      request(ctx.token, :post, path(personal), 201, input(ctx, "released-#{number}"))
    end

    [{id, task, attrs} | _] = reserves
    # Finish the original owner write at the reserved identity, outside reconciliation.
    conversation =
      Map.put(attrs, "participants", [
        %{
          "actor_type" => "agent",
          "agent_id" => worker,
          "role_label" => "worker",
          "payload" => %{"session_id" => Ids.new_session_id()}
        }
      ])

    assert {:ok, %{"conversation_id" => ^task}} =
             ConversationServer.create_task(group, task, %{
               "conversation" => conversation,
               "worker_agent_id" => worker
             })

    reconciliation_due!(id)

    assert %Request{status: status, task_conversation_id: ^task} = Repo.get!(Request, id)
    assert status in ["queued", "running"]
    refute_received :recovery_create
    assert organization_charges(ctx.org.billing_account_id) == charges_before

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, BridgeForTeams.Salix.Erpc)
    report_ctx = finish!(ctx, id, task)

    assert {:ok, %{"status" => "reported"}} =
             CommaWeb.TaskRequestTools.report(
               %{"request_id" => id, "task_id" => task, "content" => "Late result"},
               report_ctx
             )
  end

  test "reconciliation cancels an open request whose bound Task was deleted", ctx do
    personal = personal_workspace!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "deleted-task"))
    assert :ok = perform_job(Dispatch, %{"id" => id})
    assert %Request{status: "queued", task_conversation_id: task} = Repo.get!(Request, id)
    assert :ok = ConversationServer.delete_group_conversation(ctx.project.salix_group_id, task)

    reconciliation_due!(id)

    assert %Request{status: "cancelled", next_reconcile_at: nil} = Repo.get!(Request, id)
  end

  test "only current owner Home inputs can list or send to Swarms", ctx do
    personal = personal_workspace!(ctx)
    grant_credits!(personal)
    override_env(:comma_web, :swarm_test_pid, self())
    override_env(:salix_agent, :task_request_adapter_mod, CaptureTools)
    group = personal["default_group_id"]

    %{"id" => home} =
      request(ctx.token, :post, "/v1/comma/groups/#{group}/assistant-chat", 200, %{})

    messages = "/v1/comma/groups/#{group}/conversations/#{home}/messages"

    router_call(ctx.token, messages, "targets", %{"kind" => "cft_swarm"})

    assert_received {:swarm_tool, :targets, _,
                     {:ok,
                      %{
                        "targets" => [
                          %{"kind" => "cft_swarm", "target_ref" => ref, "payer" => "organization"} =
                            target
                        ]
                      }}}

    refute Map.has_key?(target, "org_id")
    refute Map.has_key?(target, "project_id")

    args = %{
      "kind" => "cft_swarm",
      "target_ref" => ref,
      "title" => "Review plans",
      "content" => "Check the schedule"
    }

    router_call(ctx.token, messages, "send", args)
    assert_received {:swarm_tool, :send, owner_turn, {:ok, %{"request_id" => id}}}

    assert %Request{status: "pending", source_kind: "personal_link"} = Repo.get!(Request, id)

    assert {:ok, %{"request_id" => ^id}} =
             CommaWeb.TaskRequestTools.send_request(args, owner_turn)

    [origin] = SalixAgent.ToolCallProvenance.origins(owner_turn)
    {:ok, outsider} = Comma.Accounts.create_user(%{"email" => "visitor-#{uniq()}@example.com"})

    for blocked <- [
          Map.merge(origin, %{"provider" => "cron", "source_actor_type" => "provider_system"}),
          Map.merge(origin, %{"provider" => "heartbeat", "source_actor_type" => "provider_system"}),
          Map.merge(origin, %{
            "proactive_handoff" => true,
            "source_actor_type" => "provider_system"
          }),
          Map.put(origin, "source_actor_type", "system"),
          put_in(origin, ["principal_ref", "subject_id"], outsider["id"])
        ] do
      turn = Map.merge(owner_turn, %{trusted_origins: [blocked], acting: {:person, blocked, nil}})
      assert {:error, :forbidden} = CommaWeb.SwarmTaskRequestTools.targets(turn)
      assert {:error, :forbidden} = CommaWeb.TaskRequestTools.send_request(args, turn)
    end

    script_router_call("send", args)

    assert {:ok, %{"message_id" => legacy_id}} =
             RouterConversationInput.append_user_message(group, %{
               "client_request_id" => "non-comma-message-#{uniq()}",
               "user_id" => ctx.user["id"],
               "content" => [%{"type" => "text", "text" => "Use the Swarm request tool."}],
               "metadata" => %{"comma_owner_interaction" => true}
             })

    assert {:ok, messages} = Conversations.list_group_conversation_messages(group, home)
    legacy = Enum.find(messages, &(&1["message_id"] == legacy_id))
    assert %{"metadata" => %{"comma_owner_interaction" => true}} = legacy
    refute Map.has_key?(legacy, "owner_comma_interaction_v1")

    settle()
    assert_received {:swarm_tool, :send, _, {:error, :forbidden}}

    override_env(:comma_core, :comma_to_cft_swarm_requests_enabled, false)

    assert {:error, :swarm_task_requests_disabled} =
             CommaWeb.SwarmTaskRequestTools.targets(owner_turn)

    assert {:error, :swarm_task_requests_disabled} =
             CommaWeb.TaskRequestTools.send_request(args, owner_turn)

    assert [%Request{id: ^id}] = Repo.all(Request)
  end

  for revocation <- [:unlink, :policy, :membership, :disabled_user, :project_role] do
    test "rejects an explicit report after #{revocation}", ctx do
      personal = personal_workspace!(ctx)
      %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "revoke"))
      assert :ok = perform_job(Dispatch, %{"id" => id})
      task = Repo.get!(Request, id).task_conversation_id
      report_ctx = finish!(ctx, id, task)
      revoke(ctx, unquote(revocation))

      assert {:error, :forbidden} =
               CommaWeb.TaskRequestTools.report(
                 %{"request_id" => id, "task_id" => task, "content" => "Company data"},
                 report_ctx
               )

      assert %Request{report_content: nil, reported_at: nil} = Repo.get!(Request, id)

      assert [] =
               all_enqueued(
                 worker: SwarmTaskRequestReceipts,
                 args: %{"id" => id, "notify" => true}
               )
    end
  end

  test "CMFT full without a bound workspace needs an L4ES hosted Profile with quota, and never falls back to Cloud",
       ctx do
    personal = personal_workspace!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "before-mode"))

    set_cmft!(ctx, nil)

    assert %{"error" => "cmft_profile_unavailable"} =
             request(ctx.token, :post, path(personal), 422, input(ctx, "no-profile"))

    assert :ok = perform_job(Dispatch, %{"id" => id})

    assert %Request{
             status: "failed",
             error_reason: "cmft_profile_unavailable",
             task_conversation_id: nil
           } = Repo.get!(Request, id)

    assert {:ok, %{"disposition" => "not_created"}} =
             Comma.Ports.CftBridge.lookup_swarm_task_request(%{
               id: id,
               salix_group_id: ctx.project.salix_group_id
             })

    assert organization_charges(ctx.org.billing_account_id) == [[0]]

    # A Profile that is rate limited now is no quota.
    %{sandbox_id: sandbox, account_id: account} = cmft_station!(ctx)
    limit_profile!(sandbox, account, SystemsClock.system_time(:millisecond) + 60_000)

    assert %{"error" => "cmft_profile_unavailable"} =
             request(ctx.token, :post, path(personal), 422, input(ctx, "rate-limited"))

    limit_profile!(sandbox, account, nil)
    assert %{"id" => _} = request(ctx.token, :post, path(personal), 201, input(ctx, "quota"))
  end

  test "an L4ES station runs a request in its own mcp_only thread: its ACK queues it, its working draft runs it, and only its signed report completes it",
       ctx do
    personal = personal_workspace!(ctx)
    %{station: station, sock: sock} = cmft_station!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "l4es"))
    key = "cft_req:" <> id
    station_id = station.id
    group = ctx.project.salix_group_id

    {sock, frame} = dispatch_to_station!(sock, id)

    assert %{
             "thread_key" => ^key,
             "outbound_mode" => "mcp_only",
             "metadata" => %{"request_id" => ^id, "event_kind" => "swarm_task_request"}
           } = frame

    assert frame["text"] =~ "Check the project schedule"
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    assert {:ok, %{srq_id: ^id, thread_key: ^key, station_id: ^station_id, role: "router"}} =
             CmftMcpToken.verify(token)

    assert %Request{status: "queued", task_conversation_id: ^key} = Repo.get!(Request, id)
    assert {:ok, ^station_id} = CmftControl.thread_affinity(key, ctx.project.id)

    assert {:ok, %{"disposition" => "not_created"}} =
             Comma.Ports.CftBridge.lookup_swarm_task_request(%{id: id, salix_group_id: group})

    assert {:error, :mcp_only_thread} =
             CommaWeb.ChannelBridge.handle_channel_outbound(station_id, %{
               "thread_key" => key,
               "text" => "a channel reply"
             })

    # A draft of another request's thread or an idle one starts nothing.
    {:ok, sock} =
      station_frame(sock, %{
        "type" => "cmft_draft",
        "thread_key" => "cft_req:srq_other",
        "status" => "working"
      })

    {:ok, sock} =
      station_frame(sock, %{"type" => "cmft_draft", "thread_key" => key, "status" => "idle"})

    assert %Request{status: "queued"} = Repo.get!(Request, id)

    {:ok, sock} =
      station_frame(sock, %{"type" => "cmft_draft", "thread_key" => key, "status" => "working"})

    assert %Request{status: "running"} = Repo.get!(Request, id)

    test_pid = self()

    override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.report", "description" => "report"}]
    end)

    override_env(:comma_web, :station_mcp_executor, fn _agent, _session, tool, args, _opts ->
      send(test_pid, {:cloud_report, tool, args})
      {:error, :forbidden}
    end)

    report = %{"request_id" => id, "task_id" => key, "content" => "Private result"}
    claims = token_claims(ctx, station_id)

    # The Router's own thread cannot report it: no signed request, so only the
    # Cloud path, which has no Task for it.
    router_token = sign_token!(claims)
    assert mcp_error?(report_call(station, router_token, report))
    assert_received {:cloud_report, "task_request.report", _}

    assert {:error, :forbidden} =
             CommaWeb.TaskRequestTools.report(report, %{
               group_id: group,
               agent_id: ctx.router.salix_agent_id,
               acting: {:person, nil, nil}
             })

    # Another request's token, a token naming another request, or a mapping
    # that names another machine.
    other =
      sign_token!(Map.merge(claims, %{srq_id: "srq_other", thread_key: "cft_req:srq_other"}))

    assert mcp_error?(report_call(station, other, report))
    assert mcp_error?(report_call(station, token, %{report | "request_id" => "srq_other"}))

    :ok =
      CmftControl.record_channel_thread(key, ctx.project.id, group, %{
        conversation_id: id,
        last_station_id: "another-station"
      })

    assert mcp_error?(report_call(station, token, report))

    :ok =
      CmftControl.record_channel_thread(key, ctx.project.id, group, %{
        conversation_id: id,
        last_station_id: station_id
      })

    assert %Request{report_content: nil, status: "running"} = Repo.get!(Request, id)

    assert [] =
             all_enqueued(worker: SwarmTaskRequestReceipts, args: %{"id" => id, "notify" => true})

    refute mcp_error?(report_call(station, token, report, "cft_tool_call"))
    refute mcp_error?(report_call(station, token, report))
    refute_received {:cloud_report, _, _}

    assert %{"status" => "completed", "report_content" => "Private result"} =
             request(ctx.token, :get, path(personal) <> "/" <> id, 200)

    assert mcp_error?(report_call(station, token, %{report | "content" => "Different"}))

    {:ok, _sock} =
      station_frame(sock, %{"type" => "cmft_draft", "thread_key" => key, "status" => "working"})

    assert %Request{status: "completed", next_reconcile_at: nil} = Repo.get!(Request, id)

    assert [_] =
             all_enqueued(worker: SwarmTaskRequestReceipts, args: %{"id" => id, "notify" => true})

    assert :ok = perform_job(SwarmTaskRequestReceipts, %{"id" => id, "notify" => true})

    notice =
      router_message!(personal["default_group_id"], "swarm-request-reported:" <> id)[
        "agent_input"
      ][:content]

    assert notice =~ "completed"
    refute notice =~ "Private result"
  end

  for revocation <- [:policy, :membership, :project_role] do
    test "a CMFT report after #{revocation} revocation is refused and saves nothing", ctx do
      personal = personal_workspace!(ctx)
      %{station: station, sock: sock} = cmft_station!(ctx)
      %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "revoked"))
      {_sock, frame} = dispatch_to_station!(sock, id)
      token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
      revoke(ctx, unquote(revocation))

      override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
        [%{"name" => "task_request.report", "description" => "report"}]
      end)

      report = %{"request_id" => id, "content" => "Private result"}
      response = report_call(station, token, report)
      assert mcp_error?(response)
      assert response.resp_body =~ "forbidden"
      refute response.resp_body =~ "bft_subsystem_unavailable"

      assert %Request{status: "queued", report_content: nil, reported_at: nil} =
               Repo.get!(Request, id)

      assert [] =
               all_enqueued(
                 worker: SwarmTaskRequestReceipts,
                 args: %{"id" => id, "notify" => true}
               )
    end
  end

  test "a lost ACK resends the same frame; leaving CMFT full cancels an open request", ctx do
    personal = personal_workspace!(ctx)
    %{station: station, sock: sock} = cmft_station!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "lost-ack"))
    stored = Repo.get!(Request, id)

    sent = Task.async(fn -> CommaWeb.CmftSwarmRequests.dispatch(stored) end)
    {sock, first} = accept_inbound_frame!(sock)
    assert {:ok, "cft_req:" <> ^id} = Task.await(sent, :infinity)
    assert %Request{status: "pending"} = Repo.get!(Request, id)

    retry = Task.async(fn -> perform_job(Dispatch, %{"id" => id}, attempt: 2) end)
    {_sock, second} = accept_inbound_frame!(sock)
    assert :ok = Task.await(retry, :infinity)
    assert second["id"] == first["id"]
    assert %Request{status: "queued"} = Repo.get!(Request, id)

    {:ok, _} = Cmft.set_execution_mode(ctx.project.id, "cloud", force: true)
    reconciliation_due!(id)
    assert %Request{status: "cancelled", next_reconcile_at: nil} = Repo.get!(Request, id)

    override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.report", "description" => "report"}]
    end)

    {:ok, _} = Cmft.set_execution_mode(ctx.project.id, "cmft", force: true)
    token = second["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
    assert mcp_error?(report_call(station, token, %{"request_id" => id, "content" => "late"}))
    assert %Request{status: "cancelled", report_content: nil} = Repo.get!(Request, id)
  end

  test "a request is pinned to its first machine: a lost ACK never moves it to another station or to Cloud, and its draft and report may come before the ACK",
       ctx do
    personal = personal_workspace!(ctx)
    %{station: first, sock: first_sock} = cmft_station!(ctx)
    group = ctx.project.salix_group_id
    first_id = first.id
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "pinned"))
    key = "cft_req:" <> id

    # The first send reaches the station but its ACK is lost to the job.
    sent = Task.async(fn -> CommaWeb.CmftSwarmRequests.dispatch(Repo.get!(Request, id)) end)
    {first_sock, frame} = accept_inbound_frame!(first_sock)
    assert {:ok, ^key} = Task.await(sent, :infinity)
    assert %Request{status: "pending", task_conversation_id: ^key} = Repo.get!(Request, id)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    # A second station is online; the first goes away.
    %{station: second} = cmft_station!(ctx)
    :ok = StationPresence.untrack(self(), group, first_id)
    assert {:ok, ^first_id} = CmftControl.thread_affinity(key, ctx.project.id)

    assert {:error, _} = perform_job(Dispatch, %{"id" => id}, attempt: 2)
    refute_received {:comma_station_channel_inbound, _, _, _}
    assert {:ok, ^first_id} = CmftControl.thread_affinity(key, ctx.project.id)
    refute second.id == first_id

    # Back in the cloud, a retry still never creates a Cloud Task.
    {:ok, _} = Cmft.set_execution_mode(ctx.project.id, "cloud", force: true)
    assert {:error, _} = perform_job(Dispatch, %{"id" => id}, attempt: 3)

    assert {:ok, %{"disposition" => "not_created"}} =
             Comma.Ports.CftBridge.lookup_swarm_task_request(%{id: id, salix_group_id: group})

    assert %Request{status: "pending", task_conversation_id: ^key} = Repo.get!(Request, id)
    {:ok, _} = Cmft.set_execution_mode(ctx.project.id, "cmft", force: true)
    CmftCache.reset_all()

    # The first station works on it before its ACK is recorded; a late ACK
    # moves nothing back, and its report completes it.
    {:ok, _sock} =
      station_frame(first_sock, %{
        "type" => "cmft_draft",
        "thread_key" => key,
        "status" => "working"
      })

    assert %Request{status: "running"} = Repo.get!(Request, id)
    assert :ok = Comma.SwarmTaskRequests.dispatched(Repo.get!(Request, id), key)
    assert %Request{status: "running"} = Repo.get!(Request, id)

    override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.report", "description" => "report"}]
    end)

    refute mcp_error?(report_call(first, token, %{"request_id" => id, "content" => "Done"}))
    assert %Request{status: "completed"} = Repo.get!(Request, id)
    assert :ok = Comma.SwarmTaskRequests.dispatched(Repo.get!(Request, id), key)
    assert %Request{status: "completed"} = Repo.get!(Request, id)
  end

  test "a request thread uses the real catalog: report takes request_id and content, and no tool call names a Router Session input",
       ctx do
    personal = personal_workspace!(ctx)
    %{station: station, sock: sock} = cmft_station!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "catalog"))
    key = "cft_req:" <> id
    {_sock, frame} = dispatch_to_station!(sock, id)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    help =
      station_call(station, token, "cft_tool_help", %{"name" => "task_request.report"})

    assert %{"tools" => [%{"name" => "task_request.report", "inputSchema" => schema}]} =
             tool_json(help)

    assert schema["required"] == ["request_id", "content"]
    refute Map.has_key?(schema["properties"], "task_id")

    test_pid = self()

    override_env(:comma_web, :station_mcp_executor, fn _agent, _session, tool, _args, opts ->
      send(test_pid, {:executed, tool, opts})
      {:ok, %{"status" => "ok"}}
    end)

    # Whatever `_meta` names (here an input of the Router Session the thread
    # shares), the call's only source is the request thread: no reply
    # placement and no person.
    for meta <- [%{}, %{"source_message_ids" => ["src_router_input"]}] do
      _ =
        station_call(
          station,
          token,
          "cft_tool_call",
          %{"name" => "fs.list_files", "arguments" => %{}},
          meta
        )

      assert_received {:executed, "fs.list_files",
                       [source_message_ids: [^key], requester_source_message_ids: []]}
    end

    refute tool_json(
             station_call(station, token, "task_request__report", %{
               "request_id" => id,
               "content" => "Catalog result"
             })
           )["is_error"]

    refute_received {:executed, "task_request.report", _}

    assert %Request{status: "completed", report_content: "Catalog result"} =
             Repo.get!(Request, id)
  end

  test "an open CMFT request fails once its session token lifetime has passed, releasing its slot",
       ctx do
    personal = personal_workspace!(ctx)
    %{sock: sock} = cmft_station!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "timeout"))
    {_sock, _frame} = dispatch_to_station!(sock, id)
    override_env(:comma_web, :cmft_mcp_token_ttl_seconds, 600)

    reconciliation_due!(id)
    assert %Request{status: "queued"} = Repo.get!(Request, id)

    stale = DateTime.add(SystemsClock.utc_now(), -601, :second)
    Repo.update_all(from(r in Request, where: r.id == ^id), set: [updated_at: stale])
    reconciliation_due!(id)

    assert %Request{
             status: "failed",
             error_reason: "cmft_request_timed_out",
             next_reconcile_at: nil
           } = Repo.get!(Request, id)

    refute Repo.exists?(
             from(r in Request,
               where: r.id == ^id and r.status in ["pending", "queued", "running"]
             )
           )
  end

  test "a binding that cannot be read changes nothing and the report can be sent again", ctx do
    personal = personal_workspace!(ctx)
    %{station: station, sock: sock} = cmft_station!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "flaky"))
    {_sock, frame} = dispatch_to_station!(sock, id)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
    override_env(:comma_web, :cmft_swarm_request_control, FlakyControl)
    override_env(:comma_web, :swarm_test_binding_down, true)

    override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.report", "description" => "report"}]
    end)

    Repo.update_all(from(r in Request, where: r.id == ^id),
      set: [next_reconcile_at: SystemsClock.utc_now()]
    )

    assert :ok = perform_job(SwarmTaskRequestReceipts, %{"reconcile_due" => true})
    assert {:error, _} = perform_job(SwarmTaskRequestReceipts, %{"reconcile_id" => id})
    assert %Request{status: "queued"} = Repo.get!(Request, id)

    report = %{"request_id" => id, "content" => "After the outage"}
    response = report_call(station, token, report)
    assert mcp_error?(response)
    assert response.resp_body =~ "bft_subsystem_unavailable"
    assert %Request{report_content: nil} = Repo.get!(Request, id)

    override_env(:comma_web, :swarm_test_binding_down, false)
    refute mcp_error?(report_call(station, token, report))
    assert %Request{status: "completed"} = Repo.get!(Request, id)
  end

  test "the CMFT request switch gates only CMFT full Swarms", ctx do
    personal = personal_workspace!(ctx)
    cmft_station!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "before-off"))
    override_env(:comma_core, :cmft_swarm_task_requests_enabled, false)

    assert %{"error" => "cmft_swarm_requests_disabled"} =
             request(ctx.token, :post, path(personal), 503, input(ctx, "off"))

    assert :ok = perform_job(Dispatch, %{"id" => id})

    assert %Request{status: "failed", error_reason: "cmft_swarm_requests_disabled"} =
             Repo.get!(Request, id)

    from(p in Project, where: p.id == ^ctx.project.id)
    |> BridgeForTeams.Repo.update_all(
      set: [cmft_workspace_mode: "workers_only", cmft_workspace_device_id: "dvc_test-workers"]
    )

    CmftCache.reset_all()

    assert %{"id" => workers} =
             request(ctx.token, :post, path(personal), 201, input(ctx, "workers-off"))

    assert :ok = perform_job(Dispatch, %{"id" => workers})
    assert %Request{status: "queued", task_conversation_id: task} = Repo.get!(Request, workers)
    refute String.starts_with?(task, "cft_req:")
  end

  test "an unreadable Profile store is not mistaken for no hosted Profile", ctx do
    %{station: station} = cmft_station!(ctx)
    project = ctx.project.id

    assert [station.id] ==
             Cmft.eligible_station_ids(project, online_station_ids: :any, require_quota: true)

    {:error, :rollback} =
      SalixStore.Repo.transaction(fn ->
        {:error, _} = SalixStore.Repo.query("SELECT 1/0")

        assert {:error, :profiles_unavailable} =
                 SalixAgent.CmftProfiles.usable_account_counts_by_sandbox(["any"], 0)

        assert {:error, _} =
                 Cmft.eligible_station_ids(project, online_station_ids: :any, require_quota: true)

        SalixStore.Repo.rollback(:rollback)
      end)
  end

  test "a request reserved in Cloud is never handed to CMFT, and later binds its Cloud Task",
       ctx do
    personal = personal_workspace!(ctx)
    group = ctx.project.salix_group_id
    router = ctx.router.salix_agent_id
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "reserved"))

    assert {:ok, worker} =
             SalixIM.Ports.TaskCreate.task_worker(%{
               group_id: group,
               tenant_id: ctx.org.salix_tenant_id
             })

    attrs = %{
      "client_request_id" => "swarm-request:" <> id,
      "title" => "Reserved Task",
      "source_refs" => %{
        "task_request_id" => id,
        "cft_swarm_request_bft_user_id" => ctx.member.id
      }
    }

    assert {:ok, task, _} =
             ConversationServer.reserve_task_conversation(group, router, worker, attrs)

    # The Swarm moves to CMFT full while Cloud holds the reservation.
    cmft_station!(ctx)
    assert {:error, _} = perform_job(Dispatch, %{"id" => id}, attempt: 2)
    refute_received {:comma_station_channel_inbound, _, _, _}
    assert %Request{status: "pending", task_conversation_id: nil} = Repo.get!(Request, id)
    {:ok, _} = Cmft.set_execution_mode(ctx.project.id, "cloud", force: true)

    conversation =
      Map.put(attrs, "participants", [
        %{
          "actor_type" => "agent",
          "agent_id" => worker,
          "role_label" => "worker",
          "payload" => %{"session_id" => Ids.new_session_id()}
        }
      ])

    assert {:ok, %{"conversation_id" => ^task}} =
             ConversationServer.create_task(group, task, %{
               "conversation" => conversation,
               "worker_agent_id" => worker
             })

    assert :ok = perform_job(Dispatch, %{"id" => id}, attempt: 3)
    assert %Request{status: "queued", task_conversation_id: ^task} = Repo.get!(Request, id)
  end

  test "a request thread is claimed once: a later or stale sender gets the first machine back",
       ctx do
    personal = personal_workspace!(ctx)
    %{station: first, sock: sock, sandbox_id: first_sandbox} = cmft_station!(ctx)
    group = ctx.project.salix_group_id
    project = ctx.project.id
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "claimed"))
    key = "cft_req:" <> id
    first_id = first.id

    claim = fn machine ->
      CmftControl.claim_request_thread(key, project, group, %{
        conversation_id: id,
        machine_id: machine
      })
    end

    assert {:ok, ^first_id} = claim.(first_id)
    assert {:ok, ^first_id} = claim.("another-station")
    assert {:ok, ^first_id} = CmftControl.thread_affinity(key, project)

    # A second station is the first choice of a sender whose read of the
    # mapping is stale: it still sends to the claimed station only.
    %{station: second} = cmft_station!(ctx)
    add_profile!(first_sandbox)
    override_env(:comma_web, :cmft_swarm_request_control, StaleAffinityControl)

    sent = Task.async(fn -> CommaWeb.CmftSwarmRequests.dispatch(Repo.get!(Request, id)) end)
    {_sock, frame} = accept_inbound_frame!(sock)
    assert {:ok, ^key} = Task.await(sent, :infinity)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
    assert {:ok, %{station_id: ^first_id}} = CmftMcpToken.verify(token)
    assert {:ok, ^first_id} = CmftControl.thread_affinity(key, project)
    refute second.id == first_id
  end

  test "a bound request whose ACK was lost waits, not fails, when the switch is off or the hosted quota runs out",
       ctx do
    personal = personal_workspace!(ctx)

    %{station: station, sock: sock, sandbox_id: sandbox, account_id: account} =
      cmft_station!(ctx)

    override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.report", "description" => "report"}]
    end)

    {sent, _sock} =
      Enum.map_reduce(["switch-off", "quota-out"], sock, fn key, sock ->
        %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, key))

        sending =
          Task.async(fn -> CommaWeb.CmftSwarmRequests.dispatch(Repo.get!(Request, id)) end)

        {sock, frame} = accept_inbound_frame!(sock)
        assert {:ok, _} = Task.await(sending, :infinity)
        {{id, frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]}, sock}
      end)

    [{off, off_token}, {quota, quota_token}] = sent

    override_env(:comma_core, :cmft_swarm_task_requests_enabled, false)
    assert :ok = perform_job(Dispatch, %{"id" => off}, attempt: 2)
    override_env(:comma_core, :cmft_swarm_task_requests_enabled, true)

    limit_profile!(sandbox, account, SystemsClock.system_time(:millisecond) + 60_000)
    assert :ok = perform_job(Dispatch, %{"id" => quota}, attempt: 2)
    refute_received {:comma_station_channel_inbound, _, _, _}

    for {id, token} <- [{off, off_token}, {quota, quota_token}] do
      assert %Request{status: "dispatch_uncertain", next_reconcile_at: %DateTime{}} =
               Repo.get!(Request, id)

      refute mcp_error?(report_call(station, token, %{"request_id" => id, "content" => "Ran"}))
      assert %Request{status: "completed"} = Repo.get!(Request, id)
    end
  end

  test "a dispatch job a dead node left executing does not hold a bound request past its timeout",
       ctx do
    personal = personal_workspace!(ctx)
    %{sock: sock} = cmft_station!(ctx)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "orphan"))
    sent = Task.async(fn -> CommaWeb.CmftSwarmRequests.dispatch(Repo.get!(Request, id)) end)
    {_sock, _frame} = accept_inbound_frame!(sock)
    assert {:ok, _} = Task.await(sent, :infinity)

    %Request{status: "pending", dispatch_job_id: job} = Repo.get!(Request, id)
    now = SystemsClock.utc_now()

    assert {1, nil} =
             Repo.update_all(from(j in Oban.Job, where: j.id == ^job),
               set: [state: "executing", attempted_at: DateTime.add(now, -60, :second)]
             )

    assert Dispatch.active?(job)

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job),
      set: [attempted_at: DateTime.add(now, -600, :second)]
    )

    refute Dispatch.active?(job)
    override_env(:comma_web, :cmft_mcp_token_ttl_seconds, 600)

    Repo.update_all(from(r in Request, where: r.id == ^id),
      set: [updated_at: DateTime.add(now, -601, :second)]
    )

    reconciliation_due!(id)

    assert %Request{status: "failed", error_reason: "cmft_request_timed_out"} =
             Repo.get!(Request, id)

    refute_received {:comma_station_channel_inbound, _, _, _}
  end

  test "a resend checks the claimed station's own hosted quota, never another station's",
       ctx do
    personal = personal_workspace!(ctx)
    %{station: first, sock: first_sock, sandbox_id: first_sandbox} = cmft_station!(ctx)
    %{station: second} = cmft_station!(ctx)
    first_account = add_profile!(first_sandbox)
    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "own-quota"))
    key = "cft_req:" <> id
    first_id = first.id

    sent = Task.async(fn -> CommaWeb.CmftSwarmRequests.dispatch(Repo.get!(Request, id)) end)
    {_sock, frame} = accept_inbound_frame!(first_sock)
    assert {:ok, ^key} = Task.await(sent, :infinity)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
    assert {:ok, %{station_id: ^first_id}} = CmftMcpToken.verify(token)

    # Only the claimed station runs out of quota; the other one still has it.
    limit_profile!(first_sandbox, first_account, SystemsClock.system_time(:millisecond) + 60_000)

    assert [second.id] ==
             Cmft.eligible_station_ids(ctx.project.id,
               online_station_ids: :any,
               require_quota: true
             )

    # A Profile store that cannot be read is retried, nothing settles.
    override_env(:comma_web, :cmft_swarm_request_control, FlakyControl)
    override_env(:comma_web, :swarm_test_profiles_down, true)
    assert {:error, _} = perform_job(Dispatch, %{"id" => id}, attempt: 2)
    assert %Request{status: "pending"} = Repo.get!(Request, id)

    override_env(:comma_web, :swarm_test_profiles_down, false)
    assert :ok = perform_job(Dispatch, %{"id" => id}, attempt: 3)
    refute_received {:comma_station_channel_inbound, _, _, _}
    assert {:ok, ^first_id} = CmftControl.thread_affinity(key, ctx.project.id)
    assert %Request{status: "dispatch_uncertain"} = Repo.get!(Request, id)

    override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.report", "description" => "report"}]
    end)

    refute mcp_error?(report_call(first, token, %{"request_id" => id, "content" => "Ran on A"}))
    assert %Request{status: "completed"} = Repo.get!(Request, id)
  end

  test "a bound Monoid workspace runs a request with its own credentials over /v1/connect", ctx do
    personal = personal_workspace!(ctx)
    device = "dvc_test-byo"
    set_cmft!(ctx, device)
    fake_workspace!(device)

    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "byo"))
    key = "cft_req:" <> id
    reads = :counters.new(1, [])
    override_env(:comma_web, :swarm_test_device_reads, reads)
    assert :ok = perform_job(Dispatch, %{"id" => id})

    # The first dispatch picks, claims and sends to the workspace on one read
    # of its device.
    assert :counters.get(reads, 1) == 1
    assert_received {:workspace_request, "run-byo", "cmft.dispatch", params, _opts}

    # A resend to the mapped workspace also reads it once.
    :counters.put(reads, 1, 0)
    assert {:ok, ^key} = CommaWeb.CmftSwarmRequests.dispatch(Repo.get!(Request, id))
    assert :counters.get(reads, 1) == 1
    assert_received {:workspace_request, "run-byo", "cmft.dispatch", %{"id" => frame_id}, _}
    assert frame_id == params["id"]
    assert %{"thread_key" => ^key, "outbound_mode" => "mcp_only"} = params
    assert Map.take(params["metadata"], ["ephemeral", "retention_days"]) == %{}
    "Bearer " <> token = params["session_mcp"]["cft"]["headers"]["Authorization"]
    assert {:ok, %{srq_id: ^id, device_id: ^device}} = CmftMcpToken.verify(token)
    assert %Request{status: "queued", task_conversation_id: ^key} = Repo.get!(Request, id)

    scope = %{
      tenant_id: ctx.org.salix_tenant_id,
      group_id: ctx.project.salix_group_id,
      device_id: device
    }

    draft = %{"thread_key" => key, "status" => "working", "project_id" => ctx.project.id}
    assert :ok = CmftRuntimeEvents.draft({:workspace, %{scope | device_id: "dvc_other"}}, draft)
    assert %Request{status: "queued"} = Repo.get!(Request, id)
    assert :ok = CmftRuntimeEvents.draft({:workspace, scope}, draft)
    assert %Request{status: "running"} = Repo.get!(Request, id)

    override_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.report", "description" => "report"}]
    end)

    report = %{"request_id" => id, "content" => "Workspace result"}

    other_device =
      sign_token!(%{
        token_claims(ctx, nil)
        | device_id: "dvc_other",
          srq_id: id,
          thread_key: key
      })

    assert bearer_report(other_device, report).status == 403
    assert %Request{status: "running"} = Repo.get!(Request, id)

    response = bearer_report(token, report)
    assert response.status == 200
    refute Jason.decode!(response.resp_body)["result"]["isError"]

    assert %{"status" => "completed", "report_content" => "Workspace result"} =
             request(ctx.token, :get, path(personal) <> "/" <> id, 200)

    # Rebinding the workspace to another device cancels what the old one held.
    %{"id" => held} = request(ctx.token, :post, path(personal), 201, input(ctx, "rebound"))
    assert :ok = perform_job(Dispatch, %{"id" => held})
    assert %Request{status: "queued"} = Repo.get!(Request, held)
    set_cmft!(ctx, "dvc_test-new")
    reconciliation_due!(held)
    assert %Request{status: "cancelled", next_reconcile_at: nil} = Repo.get!(Request, held)
  end

  test "workers_only keeps the Swarm Router and request billing in Cloud", ctx do
    personal = personal_workspace!(ctx)

    from(p in Project, where: p.id == ^ctx.project.id)
    |> BridgeForTeams.Repo.update_all(
      set: [
        execution_mode: "cmft",
        cmft_workspace_mode: "workers_only",
        cmft_workspace_device_id: "dvc_test-workers-only"
      ]
    )

    %{"id" => id} = request(ctx.token, :post, path(personal), 201, input(ctx, "workers-only"))
    assert :ok = perform_job(Dispatch, %{"id" => id})
    assert %Request{status: "queued", task_conversation_id: task} = Repo.get!(Request, id)

    report_ctx = finish!(ctx, id, task)

    assert {:ok, %{"status" => "reported"}} =
             CommaWeb.TaskRequestTools.report(
               %{"request_id" => id, "task_id" => task, "content" => "Worker result"},
               report_ctx
             )

    assert :ok = perform_job(SwarmTaskRequestReceipts, %{"id" => id, "notify" => true})

    assert %{"status" => "completed", "report_content" => "Worker result"} =
             request(ctx.token, :get, path(personal) <> "/" <> id, 200)
  end

  defp set_cmft!(ctx, device) do
    from(p in Project, where: p.id == ^ctx.project.id)
    |> BridgeForTeams.Repo.update_all(
      set: [
        execution_mode: "cmft",
        cmft_workspace_mode: if(device, do: "full"),
        cmft_workspace_device_id: device
      ]
    )

    CmftCache.reset_all()
  end

  # An L4ES managed station of the Swarm, enrolled, with one hosted Profile,
  # its socket open in this process. The Swarm is in CMFT full.
  defp cmft_station!(ctx) do
    override_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    override_env(:comma_web, :swarm_test_pid, self())
    override_env(:salix_agent, :subscription_storage_key, SystemsRuntime.Proc.random_bytes(32))
    override_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    override_env(:comma_core, :stations,
      origin: @origin,
      relay_urls: ["https://relay.comma.test"],
      gateway_keys: [String.duplicate("cd", 32)]
    )

    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    cleanup_cmft_profiles()
    on_exit(&cleanup_cmft_profiles/0)

    {:ok, sandbox} = Cmft.create_sandbox(ctx.project.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_enroll_token, enroll_token}
    station = gen_station()
    signature = sign(station, Signature.enroll_message(@origin, enroll_token, station.id))

    assert {:ok, _} =
             Comma.Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station.id,
                 "signature" => signature,
                 "version" => "0.3.0"
               },
               @origin
             )

    {:ok, pool} = Cmft.create_pool(%{"name" => "Pool #{uniq()}", "provider" => "anthropic"})

    {:ok, account} =
      Cmft.add_account(pool["id"], %{
        "label" => "hosted",
        "auth_kind" => "api_key",
        "credential" => "sk-ant-test",
        "sandbox_id" => sandbox["id"]
      })

    {:ok, _} = Cmft.set_execution_mode(ctx.project.id, "cmft", force: true)
    CmftCache.reset_all()

    {:push, _frames, sock} =
      StationSocket.init(%{station_id: station.id, version: "0.3.0", origin: @origin})

    %{station: station, sock: sock, sandbox_id: sandbox["id"], account_id: account["id"]}
  end

  # A hosted Profile for an existing sandbox (another `cmft_station!/1` clears
  # the pool).
  defp add_profile!(sandbox) do
    {:ok, pool} = Cmft.create_pool(%{"name" => "Pool #{uniq()}", "provider" => "anthropic"})

    {:ok, account} =
      Cmft.add_account(pool["id"], %{
        "label" => "hosted",
        "auth_kind" => "api_key",
        "credential" => "sk-ant-test",
        "sandbox_id" => sandbox
      })

    account["id"]
  end

  defp limit_profile!(sandbox, account, until_ms) do
    watermark =
      case BridgeForTeams.Repo.get(BridgeForTeams.Schema.CmftSandbox, sandbox) do
        %BridgeForTeams.Schema.CmftSandbox{binding_seq: seq, profile_revision: rev} ->
          {seq || 0, rev || 0}

        nil ->
          nil
      end

    :ok =
      SalixAgent.CmftProfiles.record_managed_profiles_status(
        sandbox,
        [
          %{"id" => account, "rate_limit_until_ms" => until_ms}
        ],
        watermark
      )
  end

  defp cleanup_cmft_profiles do
    tenant = SalixStore.Ids.cmft_pool_tenant_id()
    SalixStore.Repo.delete_all(from(a in "subscription_accounts", where: a.tenant_id == ^tenant))
    SalixStore.Repo.delete_all(from(c in "tenant_configs", where: c.tenant_id == ^tenant))
  end

  defp fake_workspace!(device) do
    override_env(:comma_web, :swarm_test_pid, self())
    override_env(:comma_web, :cmft_device_registry, FakeWorkspace)
    override_env(:comma_web, :cmft_connector, FakeWorkspace)

    override_env(:comma_web, :swarm_test_devices, %{
      device => %{
        "status" => "connected",
        "connector_run_id" => "run-byo",
        "meta" => %{
          "device_kind" => "stillfail",
          "capabilities" => %{"cmft_v2" => 1, "session_scoped_mcp" => 1}
        }
      }
    })
  end

  # Runs the dispatch job while this process, as the station, takes and ACKs
  # its frame.
  defp dispatch_to_station!(sock, id) do
    job = Task.async(fn -> perform_job(Dispatch, %{"id" => id}) end)
    {sock, frame} = accept_inbound_frame!(sock)
    assert :ok = Task.await(job, :infinity)
    {sock, frame}
  end

  defp accept_inbound_frame!(sock) do
    {ref, pid, frame} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    {:push, {:text, _}, sock} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref, pid, frame}, sock)

    {:ok, sock} =
      station_frame(sock, %{"type" => "channel_inbound_ack", "id" => frame["id"], "ok" => true})

    {sock, frame}
  end

  defp station_frame(sock, frame),
    do: StationSocket.handle_in({Jason.encode!(frame), opcode: :text}, sock)

  defp token_claims(ctx, station_id) do
    {:ok, record} = SalixAgent.AgentControl.get_record(ctx.router.salix_agent_id)
    {:ok, session} = SalixStore.RuntimeIds.persisted_router_session_id(record)

    %{
      tenant_id: ctx.org.salix_tenant_id,
      group_id: ctx.project.salix_group_id,
      project_id: ctx.project.id,
      agent_id: ctx.router.salix_agent_id,
      cft_session_id: session,
      role: "router",
      station_id: station_id,
      device_id: nil,
      srq_id: nil,
      thread_key: nil
    }
  end

  defp sign_token!(claims) do
    {:ok, token, _exp} = CmftMcpToken.sign(claims)
    token
  end

  defp report_call(station, token, report, via \\ "task_request__report") do
    params =
      if via == "cft_tool_call",
        do: %{
          "name" => via,
          "arguments" => %{"name" => "task_request.report", "arguments" => report}
        },
        else: %{"name" => via, "arguments" => report}

    raw =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => params
      })

    ts = Integer.to_string(SystemsClock.system_time(:second))
    message = Signature.request_message("comma-station-mcp-v1", @origin, station.id, ts, raw)

    conn(:post, "/v1/comma/stations/mcp", raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-comma-station-station", station.id)
    |> put_req_header("x-comma-station-ts", ts)
    |> put_req_header("x-comma-station-signature", sign(station, message))
    |> put_req_header("x-cmft-session-token", token)
    |> Router.call(Router.init([]))
  end

  defp station_call(station, token, name, arguments, meta \\ %{}) do
    raw =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments, "_meta" => meta}
      })

    ts = Integer.to_string(SystemsClock.system_time(:second))
    message = Signature.request_message("comma-station-mcp-v1", @origin, station.id, ts, raw)

    conn(:post, "/v1/comma/stations/mcp", raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-comma-station-station", station.id)
    |> put_req_header("x-comma-station-ts", ts)
    |> put_req_header("x-comma-station-signature", sign(station, message))
    |> put_req_header("x-cmft-session-token", token)
    |> Router.call(Router.init([]))
  end

  defp tool_json(response) do
    assert response.status == 200, response.resp_body

    %{"result" => %{"isError" => error?, "content" => [%{"text" => text}]}} =
      Jason.decode!(response.resp_body)

    case Jason.decode(text) do
      {:ok, %{} = decoded} -> Map.put(decoded, "is_error", error?)
      _ -> %{"text" => text, "is_error" => error?}
    end
  end

  defp bearer_report(token, report) do
    raw =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "task_request.report", "arguments" => report}
      })

    conn(:post, "/v1/comma/stations/mcp", raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> Router.call(Router.init([]))
  end

  defp mcp_error?(response) do
    response.status != 200 or Jason.decode!(response.resp_body)["result"]["isError"] == true
  end

  defp gen_station do
    {pub, priv} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(pub, case: :lower), priv: priv}
  end

  defp sign(%{priv: priv}, message) do
    SystemsRuntime.Proc.sign(:eddsa, :none, message, [priv, :ed25519])
    |> Base.encode16(case: :lower)
  end

  defp revoke(ctx, :policy), do: set_handoff!(ctx, false)

  defp revoke(ctx, :unlink) do
    assert {:ok, _} =
             PersonalBridge.unlink_personal_link(%{
               org_id: ctx.org.id,
               comma_user_id: ctx.user["id"]
             })
  end

  defp revoke(ctx, :membership) do
    from(m in OrgMembership, where: m.id == ^ctx.membership.id)
    |> BridgeForTeams.Repo.delete_all()
  end

  defp revoke(ctx, :disabled_user) do
    from(u in User, where: u.id == ^ctx.member.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "disabled"])
  end

  defp revoke(ctx, :project_role) do
    from(m in ProjectMembership,
      where: m.project_id == ^ctx.project.id and m.user_id == ^ctx.member.id
    )
    |> BridgeForTeams.Repo.delete_all()
  end

  defp personal_workspace!(ctx) do
    workspace = create_ready_workspace!(ctx.user["id"])
    link_personal!(ctx)
    workspace
  end

  defp link_personal!(ctx) do
    set_handoff!(ctx, true)
    verifier = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    {:ok, %{request: request}} =
      PersonalBridge.start_personal_link(%{
        comma_user_id: ctx.user["id"],
        comma_email: ctx.user["email"],
        code_challenge: Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
      })

    {:ok, %{grant: grant}} = PersonalBridge.approve_personal_link(ctx.org, ctx.member, request)

    assert {:ok, _} =
             PersonalBridge.complete_personal_link(%{
               comma_user_id: ctx.user["id"],
               grant: grant,
               code_verifier: verifier
             })
  end

  defp team_workspace!(ctx) do
    binding = insert_team_binding!(ctx)

    {:ok, workspace} =
      Comma.TeamWorkspaces.provision_for_member(%{
        org_id: ctx.org.id,
        org_name: ctx.org.name,
        org_salix_tenant_id: ctx.org.salix_tenant_id,
        bft_user_id: ctx.member.id,
        comma_user_id: ctx.user["id"],
        binding_id: binding.id,
        binding_version: binding.binding_version
      })

    activate_binding!(binding, workspace["id"])
    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    {:ok, workspace} = Comma.Workspaces.get(workspace["id"])
    workspace
  end

  defp insert_team_binding!(ctx) do
    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: ctx.org.id,
      user_id: ctx.member.id,
      comma_email: ctx.user["email"],
      comma_user_id: ctx.user["id"],
      binding_version: 1,
      status: "provisioning"
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp activate_binding!(binding, workspace_id) do
    from(b in OrgMemberCommaBinding, where: b.id == ^binding.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "active", team_workspace_id: workspace_id])
  end

  defp comma_account! do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "sender-#{uniq()}@example.com"})
    {:ok, session} = Comma.Accounts.create_session(user["id"])
    {user, session["token"]}
  end

  # Only the race needs committed Comma fixtures. Remove those exact accounts and jobs.
  defp quota_account! do
    {user, token} = comma_account!()
    user_id = user["id"]

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        requests = from(r in Request, where: r.requester_user_id == ^user_id)
        ids = Repo.all(from(r in requests, select: r.id))

        Repo.delete_all(
          from(j in Oban.Job,
            where:
              j.worker == "Comma.SwarmTaskRequests.Dispatch" and
                fragment("?->>'id'", j.args) in ^ids
          )
        )

        Repo.delete_all(requests)
        Repo.delete_all(from(w in Workspace, where: w.owner_user_id == ^user_id))
        Repo.delete_all(from(u in Comma.Accounts.User, where: u.id == ^user_id))
      end)
    end)

    {user, token}
  end

  defp quota_workspace!(user, kind, domain \\ %{}) do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    workspace_id = "wsp_quota_#{uniq()}"
    user_id = user["id"]

    attrs =
      Map.merge(domain, %{
        id: workspace_id,
        owner_user_id: user_id,
        kind: kind,
        salix_tenant_id: tenant,
        salix_group_id: group,
        salix_router_agent_id: Ids.new_agent_id(group),
        group_generation: "quota-test",
        billing_owner_id: "quota-#{workspace_id}"
      })

    Repo.insert!(struct!(Workspace, attrs))

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace_id,
      user_id: user_id,
      role: "owner"
    })

    {:ok, workspace} = Comma.Workspaces.get(workspace_id)
    workspace
  end

  defp set_handoff!(ctx, enabled) do
    from(o in Organization, where: o.id == ^ctx.org.id)
    |> BridgeForTeams.Repo.update_all(set: [allow_personal_to_cft: enabled])
  end

  defp finish!(ctx, id, task) do
    group = ctx.project.salix_group_id

    assert {:ok, _} =
             ConversationServer.update_group_conversation(group, task, %{"status" => "completed"})

    jobs = all_enqueued(worker: SwarmTaskRequestReceipts, args: %{"id" => id, "task" => task})
    assert jobs != []
    for job <- jobs, do: assert(:ok = perform_job(SwarmTaskRequestReceipts, job.args))

    %{content: content, trusted_origin: origin, billing_context: billing} =
      router_message!(group, "swarm-request-report:" <> task)["agent_input"]

    assert content =~ task
    assert billing["bft_user_id"] == ctx.member.id
    assert billing["billing_account_id"] == ctx.org.billing_account_id

    %{group_id: group, agent_id: ctx.router.salix_agent_id, acting: {:person, origin, nil}}
  end

  defp reconciliation_due!(id) when is_binary(id), do: reconciliation_due!([id])

  defp reconciliation_due!(ids) when is_list(ids) do
    now = SystemsClock.utc_now()
    count = length(ids)

    assert {^count, nil} =
             Repo.update_all(from(r in Request, where: r.id in ^ids),
               set: [next_reconcile_at: now]
             )

    assert :ok = perform_job(SwarmTaskRequestReceipts, %{"reconcile_due" => true})

    for id <- ids do
      assert_enqueued(worker: SwarmTaskRequestReceipts, args: %{"reconcile_id" => id})
      assert :ok = perform_job(SwarmTaskRequestReceipts, %{"reconcile_id" => id})
    end
  end

  defp router_message!(group, source) do
    assert {:ok, messages} = router_messages(group)
    message = Enum.find(messages, &(&1["source_message_id"] == source))
    assert message
    message
  end

  defp router_messages(group) do
    assert {:ok, %{"conversation_id" => router}} = RouterConversationInput.ensure(group)
    Conversations.list_group_conversation_messages(group, router)
  end

  defp seed_request_clones!(template_id, prefix, numbers) do
    template =
      Repo.get!(Request, template_id)
      |> Map.take(Request.__schema__(:fields))

    rows =
      for number <- numbers do
        %{
          template
          | id: "srq_seed_#{prefix}_#{number}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
            client_request_id: "#{prefix}-#{number}",
            dispatch_job_id: nil,
            task_conversation_id: nil,
            next_reconcile_at: nil
        }
      end

    expected = Enum.count(numbers)
    assert {^expected, nil} = Repo.insert_all(Request, rows)
  end

  defp input(ctx, key) do
    %{
      "org_id" => ctx.org.id,
      "project_id" => ctx.project.id,
      "client_request_id" => key,
      "title" => "Swarm request",
      "content" => "Check the project schedule"
    }
  end

  defp path(workspace), do: "/v1/comma/workspaces/#{workspace["id"]}/swarm-requests"
  defp targets_path(workspace), do: "/v1/comma/workspaces/#{workspace["id"]}/cft-swarm-targets"

  defp request(token, method, path, status, body \\ nil) do
    response = call(token, method, path, body)
    assert response.status == status, inspect(response.resp_body)
    Jason.decode!(response.resp_body)
  end

  defp call(token, method, path, body) do
    request = conn(method, path, if(body, do: Jason.encode!(body)))

    request =
      if token, do: put_req_header(request, "authorization", "Bearer " <> token), else: request

    request
    |> put_req_header("content-type", "application/json")
    |> Router.call(Router.init([]))
  end

  defp organization_charges(account) do
    BillingCore.Repo.query!(
      "SELECT count(*) FROM credit_ledger WHERE billing_account_id = $1",
      [account]
    ).rows
  end

  defp override_env(app, key, value) do
    previous = SystemsRuntime.get_env(app, key)
    SystemsRuntime.put_env(app, key, value)

    on_exit(fn ->
      if previous == nil,
        do: SystemsRuntime.delete_env(app, key),
        else: SystemsRuntime.put_env(app, key, previous)
    end)
  end

  defp router_call(token, messages, tool, params) do
    script_router_call(tool, params)

    request(token, :post, messages, 202, %{
      "client_request_id" => "human-message-#{uniq()}",
      "message" => %{"type" => "text", "text" => "Use the Swarm request tool."}
    })

    settle()
  end

  defp script_router_call(tool, params) do
    SalixAgent.LLM.Mock.script([
      {:assistant, "",
       [
         %{
           id: "tool-#{uniq()}",
           name: "call",
           args: %{"tool" => "task_request." <> tool, "params" => params}
         }
       ]},
      {:assistant, "", [%{id: "done-#{uniq()}", name: "end_turn", args: %{"outcome" => "done"}}]}
    ])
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

    assert {:ok, _} =
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: workspace["billing_account_id"],
               credits: 100,
               valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
               expires_at: DateTime.add(SystemsClock.utc_now(), 1, :day),
               source_type: "manual_contract",
               source_id: "swarm-request-test",
               source_event_id: workspace["id"],
               idempotency_key: workspace["id"]
             })
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])
end
