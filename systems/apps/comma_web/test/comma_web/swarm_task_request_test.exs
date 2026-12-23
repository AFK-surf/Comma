defmodule CommaWeb.SwarmTaskRequestTest do
  use Comma.DataCase, async: false

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.CommaWeb", "Elixir.Comma", "Elixir.BridgeForTeams"]

  use Oban.Testing, repo: Comma.Repo

  import CommaWeb.SwarmTaskRequestSupport,
    except: [all_enqueued: 1, perform_job: 2, perform_job: 3, assert_enqueued: 1]

  alias BridgeForTeams.{Memberships, Orgs}
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias Comma.SwarmTaskRequests.{Dispatch, Request}
  alias CommaWeb.SwarmTaskRequestReceipts

  alias CommaWeb.SwarmTaskRequestSupport.{
    LegacySalix,
    LookupOnlySalix,
    LegacyObserver,
    CaptureTools
  }

  alias Ecto.Adapters.SQL.Sandbox
  alias SalixIM.{ConversationServer, Conversations, RouterConversationInput}
  alias SalixStore.Ids

  @moduletag :capture_log

  setup tags, do: setup_swarm_task_request!(tags)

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
end
