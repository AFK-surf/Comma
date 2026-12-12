defmodule BridgeForTeamsWeb.OperatorChatTest do
  @moduledoc """
  An AI colleague in chat, end to end through real Salix (Group, Router,
  schedules): its Day 1 starts when its first chat connect is ready, once;
  its role reaches the Group description that group triage reads; and its
  direct lead confirms or extends its probation by a private message
  (`swarm.decide_probation`), which nobody else and no group chat can do.
  The provider directory is scripted; everything else is real.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Operators, Repo}
  alias BridgeForTeams.Operators.Reachability
  alias BridgeForTeams.Salix.Erpc
  alias BridgeForTeams.Schema.{AuditLog, Project, ReconcileOutbox}
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias SalixAgent.Tools.OperatorProbation, as: Tool

  @connect "imc_colleague"

  defmodule DirectoryClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def data_policy_people(_tenant_id, _group_id, connect_id, email) do
      if change = Process.delete(:during_directory_read), do: change.()

      case Map.get(Process.get(:directory, %{}), {connect_id, email}) do
        nil -> {:ok, []}
        id -> {:ok, [%{"id" => id, "email" => email}]}
      end
    end
  end

  setup %{conn: conn} do
    %{user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")

    {:ok, project} =
      Operators.hire(org, owner, %{
        "name" => "Support colleague",
        "role_template" => "customer_support",
        "charter" => "Answer customer tickets in the support channel. Never promise refunds.",
        "lead_user_id" => lead.id
      })

    CanonicalAgentClient.drain()

    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, DirectoryClient)
    group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)

    on_exit(fn ->
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)

      if group_context,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, group_context),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    end)

    Process.put(:directory, %{{@connect, lead.email} => "ou_lead"})
    %{org: org, owner: owner, lead: lead, project: Repo.get!(Project, project.id)}
  end

  describe "Day 1" do
    test "starts on the first ready chat connect, once", %{org: org, project: project} do
      # Hired with no chat connect: nothing reports yet.
      assert schedule(project, "day1") == nil
      assert schedule(project, "day1_report") == nil

      # A provider that cannot find the lead by email starts nothing.
      assert :ok = Reachability.connect_ready(project, "telegram")
      assert reachable_rows(project) == []

      # A Slack install completes in Salix.
      assert :ok =
               Salix.Bindings.Operators.connect_ready(
                 org.salix_tenant_id,
                 project.salix_group_id,
                 "slack"
               )

      CanonicalAgentClient.drain()

      now_ms = SystemsClock.system_time(:millisecond)
      assert %{"run_at" => day1_at} = schedule(project, "day1")
      assert %{"run_at" => report_at} = schedule(project, "day1_report")
      assert day1_at - now_ms <= 15_000
      assert report_at - day1_at == 8 * 3_600_000
      assert %DateTime{} = Repo.get!(Project, project.id).operator_greeted_at

      # Day 1 fired (a one-shot schedule is deleted). A second connect, and a
      # replay of the row that greeted, report nothing again.
      assert :ok = Erpc.delete_schedule(Operators.schedule_id(project, "day1"))
      assert :ok = Reachability.connect_ready(project, "feishu")
      assert length(reachable_rows(project)) == 2

      [row | _verify] = reachable_rows(project)
      # A replay names the same occurrence; one that fired is not made again.
      assert {:ok, :converged} = with_erpc(fn -> Operators.bootstrap_from_outbox(row.payload) end)
      assert (schedule(project, "day1") || %{})["run_at"] in [nil, day1_at]
    end

    test "the role reaches the Group description group triage reads", %{project: project} do
      {:ok, group} = Salix.Control.Groups.get(project.salix_group_id)
      assert group["description"] =~ "Customer support and feedback"
      assert group["description"] =~ "Never promise refunds"
      assert byte_size(group["description"]) <= 500
      # Marks the Group an AI colleague's for the chat intake's pause check.
      assert group["operator"] == true
    end
  end

  defmodule UnavailableGroupMark do
    def get_group(_id), do: {:error, :unavailable}
    def update_group(_id, _tenant, _attrs), do: {:error, :unavailable}
  end

  defmodule InternalFeishuAppStore do
    @moduledoc false
    def get_feishu_tenant_app(_tenant_id) do
      {:ok, %{"app_id" => "cli_ops_pause", "app_secret" => "ops-secret"}}
    end
  end

  defmodule InternalFeishuAPI do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/open-apis/auth/v3/tenant_access_token/internal"} = conn, _opts) do
      json(conn, %{"code" => 0, "tenant_access_token" => "ops-token"})
    end

    def call(%{method: "GET", request_path: "/open-apis/im/v1/chats/" <> chat_id} = conn, _opts) do
      json(conn, %{
        "code" => 0,
        "data" => %{"chat_id" => chat_id, "external" => false, "chat_mode" => "p2p"}
      })
    end

    def call(
          %{method: "GET", request_path: "/open-apis/contact/v3/users/" <> open_id} = conn,
          _opts
        ) do
      json(conn, %{
        "code" => 0,
        "data" => %{
          "user" => %{
            "open_id" => open_id,
            "name" => "Lin",
            "status" => %{"is_activated" => true, "is_frozen" => false}
          }
        }
      })
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")

    defp json(conn, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  describe "pausing" do
    test "a failed first Group mark cannot report a completed pause while intake still accepts messages",
         %{org: org, owner: owner} do
      {:ok, plain} =
        BridgeForTeams.Projects.create_project(org.id, %{"name" => "Ops desk"},
          creator_user_id: owner.id
        )

      CanonicalAgentClient.drain()
      plain = Repo.get!(Project, plain.id)

      with_erpc(fn ->
        {:ok, upgraded} =
          Operators.update_operator(org, plain, owner, %{
            "role_template" => "custom",
            "charter" => "Watch the ops desk."
          })

        SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, UnavailableGroupMark)

        reason =
          try do
            BridgeForTeamsWeb.DashboardOperators.pause(org, owner, upgraded, %{"paused" => true})
          after
            SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Erpc)
          end

        assert {:error, _, _, _, _} = reason
        {:ok, badge} = Operators.overview(org, Repo.get!(Project, plain.id), owner)

        intake =
          SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
            plain.salix_group_id,
            "Feishu message from Lin: hi",
            %{
              "provider" => "feishu",
              "connect_id" => @connect,
              "chat_type" => "p2p",
              "sender_open_id" => "ou_lin"
            },
            "om_pause_mark_unavailable"
          )

        refute {badge["operator"]["status"], intake} == {"paused", {:ok, :queued}}
      end)
    end

    # A Swarm already in a chat is made an AI colleague and paused before its
    # first row ran: the pause marks its Group, so its Router hears no person.
    test "a Swarm made an Operator and paused before its first row hears no person", ctx do
      %{org: org, owner: owner} = ctx

      {:ok, plain} =
        BridgeForTeams.Projects.create_project(org.id, %{"name" => "Ops desk"},
          creator_user_id: owner.id
        )

      CanonicalAgentClient.drain()
      plain = Repo.get!(Project, plain.id)

      with_erpc(fn ->
        {:ok, upgraded} =
          Operators.update_operator(org, plain, owner, %{
            "role_template" => "custom",
            "charter" => "Watch the ops desk."
          })

        # No row ran: the Group is not marked yet.
        {:ok, group} = Salix.Control.Groups.get(upgraded.salix_group_id)
        refute group["operator"]

        assert {:ok, %{"paused" => true}} = Operators.set_paused(org, upgraded, owner, true)
      end)

      {:ok, group} = Salix.Control.Groups.get(plain.salix_group_id)
      assert group["operator"] == true

      prev_feishu_api = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
      prev_app_store = SystemsRuntime.get_env(:salix_im, :provider_app_store_mod)
      feishu_base = SalixIM.TestSupport.BanditServer.serve_shared_plug!(InternalFeishuAPI)
      SalixIM.Provider.Feishu.API.reset_token_cache()
      SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{feishu_base}/open-apis")
      SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, InternalFeishuAppStore)

      on_exit(fn ->
        if prev_feishu_api,
          do: SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, prev_feishu_api),
          else: SystemsRuntime.delete_env(:salix_im, :feishu_api_base_url)

        if prev_app_store,
          do: SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, prev_app_store),
          else: SystemsRuntime.delete_env(:salix_im, :provider_app_store_mod)
      end)

      now = SystemsClock.system_time(:millisecond)

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(plain.salix_group_id, @connect),
          %{
            "tenant_id" => org.salix_tenant_id,
            "group_id" => plain.salix_group_id,
            "connect_id" => @connect,
            "provider" => "feishu",
            "app_id" => "cli_ops_pause",
            "tenant_key" => "tk_ops",
            "created_at" => now,
            "updated_at" => now
          }
        )

      assert {:error, {:ignored, :swarm_paused}} =
               SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                 plain.salix_group_id,
                 "Feishu message from Lin:\nhi",
                 %{
                   "provider" => "feishu",
                   "connect_id" => @connect,
                   "chat_id" => "oc_dm",
                   "chat_type" => "p2p",
                   "tenant_key" => "tk_ops",
                   "sender_tenant_key" => "tk_ops",
                   "sender_open_id" => "ou_lin"
                 },
                 "om_paused_upgrade"
               )
    end
  end

  describe "the lead decides the probation in chat" do
    test "the lead's private message confirms it, and the Router hears it", ctx do
      %{project: project, lead: lead} = ctx

      assert %{"status" => "confirmed"} =
               Jason.decode!(
                 Tool.decide(%{"decision" => "confirm"}, tool_ctx(project, dm("ou_lead")))
               )

      confirmed = Repo.get!(Project, project.id)
      assert confirmed.operator_probation_ends_at == nil

      assert Repo.exists?(
               from(a in AuditLog,
                 where:
                   a.actor_user_id == ^lead.id and a.resource_id == ^project.id and
                     a.action == "project.operator_updated"
               )
             )

      CanonicalAgentClient.drain()
      org = Repo.get!(BridgeForTeams.Schema.Organization, project.org_id)
      {:ok, router} = Erpc.get_agent(router(project), org.salix_tenant_id)
      assert router["system_prompt"] =~ "You are confirmed in this role"
    end

    test "the lead extends it by some days", %{project: project} do
      assert %{"status" => "extended"} =
               Jason.decode!(
                 Tool.decide(
                   %{"decision" => "extend", "days" => 14},
                   tool_ctx(project, dm("ou_lead"))
                 )
               )

      ends_at = Repo.get!(Project, project.id).operator_probation_ends_at
      days = DateTime.diff(ends_at, SystemsClock.utc_now(), :second) / 86_400
      assert days > 13.9 and days <= 14
    end

    # The lead confirms in the dashboard while a chat extension waits on the
    # lead's identity: the extension is refused, the probation stays ended.
    test "a pending chat extension cannot reopen a probation that its lead just confirmed", ctx do
      Process.put(:during_directory_read, fn ->
        assert {:ok, %{operator_probation_ends_at: nil}} =
                 Operators.update_operator(ctx.org, ctx.project, ctx.lead, %{"graduate" => true})
      end)

      assert_raise RuntimeError, ~r/probation_changed/, fn ->
        Tool.decide(%{"decision" => "extend", "days" => 7}, tool_ctx(ctx.project, dm("ou_lead")))
      end

      assert Repo.get!(Project, ctx.project.id).operator_probation_ends_at == nil
    end

    # The other way round: the lead extends in the dashboard while a chat
    # confirmation waits; the confirmation is refused, the extension stays.
    test "a pending chat confirmation cannot end a probation that its lead just extended", ctx do
      Process.put(:during_directory_read, fn ->
        assert {:ok, %{operator_probation_ends_at: %DateTime{}}} =
                 Operators.update_operator(ctx.org, ctx.project, ctx.lead, %{
                   "probation_days" => 21
                 })
      end)

      assert_raise RuntimeError, ~r/probation_changed/, fn ->
        Tool.decide(%{"decision" => "confirm"}, tool_ctx(ctx.project, dm("ou_lead")))
      end

      ends_at = Repo.get!(Project, ctx.project.id).operator_probation_ends_at
      assert DateTime.diff(ends_at, SystemsClock.utc_now(), :second) > 20 * 86_400
    end

    test "nobody else, no group chat and no schedule decides", %{project: project} do
      before = Repo.get!(Project, project.id).operator_probation_ends_at

      cases = [
        {"not_lead", dm("ou_mallory")},
        {"not_private", Map.put(dm("ou_lead"), "provider_context", group_context())},
        {"only for your lead's own message",
         Map.put(dm("ou_lead"), "source_actor_type", "schedule")}
      ]

      for {expected, origin} <- cases do
        error =
          assert_raise RuntimeError, fn ->
            Tool.decide(%{"decision" => "confirm"}, tool_ctx(project, origin))
          end

        assert error.message =~ expected
      end

      assert Repo.get!(Project, project.id).operator_probation_ends_at == before
    end
  end

  test "a CFT Swarm not marked operator cannot record a probation", %{project: project} do
    before = Repo.get!(Project, project.id).operator_probation_ends_at
    org = Repo.get!(BridgeForTeams.Schema.Organization, project.org_id)

    {:ok, _group} =
      Salix.Control.Groups.update(
        project.salix_group_id,
        %{"operator" => false},
        org.salix_tenant_id
      )

    error =
      assert_raise RuntimeError, fn ->
        Tool.decide(%{"decision" => "confirm"}, tool_ctx(project, dm("ou_lead")))
      end

    assert error.message =~ "not available in this Swarm"
    assert Repo.get!(Project, project.id).operator_probation_ends_at == before
  end

  defp with_erpc(fun) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Erpc)

    try do
      fun.()
    after
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)
    end
  end

  defp schedule(project, kind) do
    case Erpc.get_schedule(Operators.schedule_id(project, kind)) do
      {:ok, schedule} -> schedule
      {:error, :not_found} -> nil
    end
  end

  defp reachable_rows(project) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == "project" and r.aggregate_id == ^project.id and r.op == ^Operators.op() and
          fragment("?->>'mode' = 'reachable'", r.payload)
    )
    |> Repo.all()
  end

  defp dm(open_id) do
    %{
      "provider" => "feishu",
      "source_actor_type" => "provider_user",
      "source_message_id" => "om_decide",
      "principal_ref" => %{"connect_id" => @connect, "subject_id" => open_id},
      "provider_context" => %{
        "connect_id" => @connect,
        "chat_id" => "oc_dm",
        "chat_type" => "p2p",
        "message_id" => "om_decide"
      }
    }
  end

  defp group_context,
    do: %{
      "connect_id" => @connect,
      "chat_id" => "oc_team",
      "chat_type" => "group",
      "message_id" => "om_decide"
    }

  defp tool_ctx(project, origin) do
    org = Repo.get!(BridgeForTeams.Schema.Organization, project.org_id)

    %{
      role: "router",
      agent_id: router(project),
      tenant_id: org.salix_tenant_id,
      group_id: project.salix_group_id,
      source_message_ids: ["om_decide"],
      trusted_origin: origin,
      trusted_origins: [origin]
    }
  end

  defp router(project) do
    {:ok, %{"router_agent_id" => router}} = Salix.Control.Groups.get(project.salix_group_id)
    router
  end
end
