defmodule CommaWeb.SwarmTaskRequestCmftTest do
  use Comma.DataCase, async: false

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.CommaWeb", "Elixir.Comma", "Elixir.BridgeForTeams"]

  use Oban.Testing, repo: Comma.Repo

  import CommaWeb.SwarmTaskRequestSupport,
    except: [all_enqueued: 1, perform_job: 2, perform_job: 3, assert_enqueued: 1]

  alias BridgeForTeams.Schema.Project
  alias BridgeForTeams.Cmft
  alias Comma.Ports.CmftControl
  alias Comma.Ports.CmftControl.Cache, as: CmftCache
  alias Comma.SwarmTaskRequests.{Dispatch, Request}

  alias CommaWeb.{
    CmftMcpToken,
    CmftRuntimeEvents,
    StationPresence,
    SwarmTaskRequestReceipts
  }

  alias CommaWeb.SwarmTaskRequestSupport.{FlakyControl, StaleAffinityControl}
  alias SalixIM.ConversationServer
  alias SalixStore.Ids

  @moduletag :capture_log

  setup tags, do: setup_swarm_task_request!(tags)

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
end
