defmodule CommaWeb.SwarmTaskRequestSupport do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Ecto.Query
  import Comma.WorkspaceTestSupport, only: [create_ready_workspace!: 1]
  alias Comma.Repo
  require SystemsRuntime.Proc

  import SalixAgent.TestSupport.Settle, only: [settle: 0]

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
  alias Comma.Ports.CmftControl.Cache, as: CmftCache
  alias Comma.Stations.Signature
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.SwarmTaskRequests.{Dispatch, Request}

  alias CommaWeb.{
    CmftMcpToken,
    Router,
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

  @origin "https://api.comma.test"

  def setup_swarm_task_request!(tags \\ %{}) do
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

  def set_cmft!(ctx, device) do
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
  def cmft_station!(ctx) do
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
  def add_profile!(sandbox) do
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

  def limit_profile!(sandbox, account, until_ms) do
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

  def cleanup_cmft_profiles do
    tenant = SalixStore.Ids.cmft_pool_tenant_id()
    SalixStore.Repo.delete_all(from(a in "subscription_accounts", where: a.tenant_id == ^tenant))
    SalixStore.Repo.delete_all(from(c in "tenant_configs", where: c.tenant_id == ^tenant))
  end

  def fake_workspace!(device) do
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
  def dispatch_to_station!(sock, id) do
    job = Task.async(fn -> perform_job(Dispatch, %{"id" => id}) end)
    {sock, frame} = accept_inbound_frame!(sock)
    assert :ok = Task.await(job, :infinity)
    {sock, frame}
  end

  def accept_inbound_frame!(sock) do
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

  def station_frame(sock, frame),
    do: StationSocket.handle_in({Jason.encode!(frame), opcode: :text}, sock)

  def token_claims(ctx, station_id) do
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

  def sign_token!(claims) do
    {:ok, token, _exp} = CmftMcpToken.sign(claims)
    token
  end

  def report_call(station, token, report, via \\ "task_request__report") do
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

  def station_call(station, token, name, arguments, meta \\ %{}) do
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

  def tool_json(response) do
    assert response.status == 200, response.resp_body

    %{"result" => %{"isError" => error?, "content" => [%{"text" => text}]}} =
      Jason.decode!(response.resp_body)

    case Jason.decode(text) do
      {:ok, %{} = decoded} -> Map.put(decoded, "is_error", error?)
      _ -> %{"text" => text, "is_error" => error?}
    end
  end

  def bearer_report(token, report) do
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

  def mcp_error?(response) do
    response.status != 200 or Jason.decode!(response.resp_body)["result"]["isError"] == true
  end

  def gen_station do
    {pub, priv} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(pub, case: :lower), priv: priv}
  end

  def sign(%{priv: priv}, message) do
    SystemsRuntime.Proc.sign(:eddsa, :none, message, [priv, :ed25519])
    |> Base.encode16(case: :lower)
  end

  def revoke(ctx, :policy), do: set_handoff!(ctx, false)

  def revoke(ctx, :unlink) do
    assert {:ok, _} =
             PersonalBridge.unlink_personal_link(%{
               org_id: ctx.org.id,
               comma_user_id: ctx.user["id"]
             })
  end

  def revoke(ctx, :membership) do
    from(m in OrgMembership, where: m.id == ^ctx.membership.id)
    |> BridgeForTeams.Repo.delete_all()
  end

  def revoke(ctx, :disabled_user) do
    from(u in User, where: u.id == ^ctx.member.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "disabled"])
  end

  def revoke(ctx, :project_role) do
    from(m in ProjectMembership,
      where: m.project_id == ^ctx.project.id and m.user_id == ^ctx.member.id
    )
    |> BridgeForTeams.Repo.delete_all()
  end

  def personal_workspace!(ctx) do
    workspace = create_ready_workspace!(ctx.user["id"])
    link_personal!(ctx)
    workspace
  end

  def link_personal!(ctx) do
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

  def team_workspace!(ctx) do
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

  def insert_team_binding!(ctx) do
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

  def activate_binding!(binding, workspace_id) do
    from(b in OrgMemberCommaBinding, where: b.id == ^binding.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "active", team_workspace_id: workspace_id])
  end

  def comma_account! do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "sender-#{uniq()}@example.com"})
    {:ok, session} = Comma.Accounts.create_session(user["id"])
    {user, session["token"]}
  end

  # Only the race needs committed Comma fixtures. Remove those exact accounts and jobs.
  def quota_account! do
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

  def quota_workspace!(user, kind, domain \\ %{}) do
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

  def set_handoff!(ctx, enabled) do
    from(o in Organization, where: o.id == ^ctx.org.id)
    |> BridgeForTeams.Repo.update_all(set: [allow_personal_to_cft: enabled])
  end

  def finish!(ctx, id, task) do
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

  def reconciliation_due!(id) when is_binary(id), do: reconciliation_due!([id])

  def reconciliation_due!(ids) when is_list(ids) do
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

  def router_message!(group, source) do
    assert {:ok, messages} = router_messages(group)
    message = Enum.find(messages, &(&1["source_message_id"] == source))
    assert message
    message
  end

  def router_messages(group) do
    assert {:ok, %{"conversation_id" => router}} = RouterConversationInput.ensure(group)
    Conversations.list_group_conversation_messages(group, router)
  end

  def seed_request_clones!(template_id, prefix, numbers) do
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

  def input(ctx, key) do
    %{
      "org_id" => ctx.org.id,
      "project_id" => ctx.project.id,
      "client_request_id" => key,
      "title" => "Swarm request",
      "content" => "Check the project schedule"
    }
  end

  def path(workspace), do: "/v1/comma/workspaces/#{workspace["id"]}/swarm-requests"
  def targets_path(workspace), do: "/v1/comma/workspaces/#{workspace["id"]}/cft-swarm-targets"

  def request(token, method, path, status, body \\ nil) do
    response = call(token, method, path, body)
    assert response.status == status, inspect(response.resp_body)
    Jason.decode!(response.resp_body)
  end

  def call(token, method, path, body) do
    request = conn(method, path, if(body, do: Jason.encode!(body)))

    request =
      if token, do: put_req_header(request, "authorization", "Bearer " <> token), else: request

    request
    |> put_req_header("content-type", "application/json")
    |> Router.call(Router.init([]))
  end

  def organization_charges(account) do
    BillingCore.Repo.query!(
      "SELECT count(*) FROM credit_ledger WHERE billing_account_id = $1",
      [account]
    ).rows
  end

  def override_env(app, key, value) do
    previous = SystemsRuntime.get_env(app, key)
    SystemsRuntime.put_env(app, key, value)

    on_exit(fn ->
      if previous == nil,
        do: SystemsRuntime.delete_env(app, key),
        else: SystemsRuntime.put_env(app, key, previous)
    end)
  end

  def router_call(token, messages, tool, params) do
    script_router_call(tool, params)

    request(token, :post, messages, 202, %{
      "client_request_id" => "human-message-#{uniq()}",
      "message" => %{"type" => "text", "text" => "Use the Swarm request tool."}
    })

    settle()
  end

  def script_router_call(tool, params) do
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

  def grant_credits!(workspace) do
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

  def uniq, do: SystemsRuntime.Proc.unique_integer([:positive])
end
