defmodule CommaWeb.SwarmTaskRequestTest do
  use Comma.DataCase, async: false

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

  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.SwarmTaskRequests.{Dispatch, Request}
  alias CommaWeb.{Router, SwarmTaskRequestReceipts}
  alias Ecto.Adapters.SQL.Sandbox
  alias SalixIM.{ConversationServer, Conversations, RouterConversationInput}
  alias SalixStore.Ids

  defmodule LegacySalix do
    defdelegate get_agent(agent, tenant), to: BridgeForTeams.Salix.Erpc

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

    def create_swarm_request_task_conversation(_group, _router, _attrs, _requester) do
      send(SystemsRuntime.get_env(:comma_web, :swarm_test_pid), :recovery_create)
      {:error, :unexpected_create}
    end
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
               CommaWeb.TaskRequestTools.report(report, %{report_ctx | trusted_origin: nil})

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

    for number <- 1..10, do: request(ctx.token, :post, path, 201, input.(number))

    request(ctx.token, :post, path, 429, input.(11))
    request(ctx.token, :post, path, 201, input.(1))
    Repo.update_all(Request, set: [status: "completed"])
    for number <- 11..20, do: request(ctx.token, :post, path, 201, input.(number))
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

      for number <- 1..9 do
        {token, workspace} = Enum.at(accounts, rem(number, 2))
        request(token, :post, path(workspace), 201, input(ctx, "active-#{number}"))
      end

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

      for number <- 11..20 do
        {token, workspace} = Enum.at(accounts, rem(number, 2))
        request(token, :post, path(workspace), 201, input(ctx, "daily-#{number}"))
      end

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

    for number <- 1..9 do
      request(ctx.token, :post, path(personal), 201, input(ctx, "in-flight-#{number}"))
    end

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
               %{group_id: group, agent_id: ctx.router.salix_agent_id, trusted_origin: origin}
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
      turn = Map.merge(owner_turn, %{trusted_origin: blocked, trusted_origins: [blocked]})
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

  test "refuses the existing CMFT full mode at submission and after mode drift", ctx do
    personal = personal_workspace!(ctx)

    %{"id" => id} =
      request(ctx.token, :post, path(personal), 201, input(ctx, "before-mode-change"))

    set_cmft!(ctx)

    assert %{"error" => "cmft_handoff_unsupported"} =
             request(ctx.token, :post, path(personal), 422, input(ctx, "after-mode-change"))

    assert :ok = perform_job(Dispatch, %{"id" => id})

    assert %Request{
             status: "failed",
             error_reason: "cmft_handoff_unsupported",
             task_conversation_id: nil
           } =
             Repo.get!(Request, id)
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

  defp set_cmft!(ctx) do
    from(p in Project, where: p.id == ^ctx.project.id)
    |> BridgeForTeams.Repo.update_all(
      set: [
        execution_mode: "cmft",
        cmft_workspace_mode: "full",
        cmft_workspace_device_id: "dvc_test-full"
      ]
    )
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

    %{group_id: group, agent_id: ctx.router.salix_agent_id, trusted_origin: origin}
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
