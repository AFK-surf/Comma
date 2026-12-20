defmodule BridgeForTeamsWeb.CrossSwarmAsksTest do
  @moduledoc """
  Cross-Swarm asks end to end: a person asks Swarm A's Router, A's Router
  asks Swarm B through `swarm.ask_department`, B answers in its own real Task
  (its Router hears nothing), and the answer goes back to A's chat at once
  (`auto_reply`) or after a lead of B approves it through the Dashboard API or
  a Feishu or Lark card (`lead_approval`, the default). The cards and the
  delivery into A's Router are scripted; the Task, its status publication
  and the settlement are real.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  import Ecto.Query

  alias BridgeForTeams.{CrossSwarmAsks, Memberships, Observability, Repo}
  alias BridgeForTeams.Schema.{CrossSwarmAsk, Project}
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias SalixAgent.Tools.CrossSwarmAsk, as: Tool
  alias SalixIM.{ConversationPlacement, Conversations, RouterConversationInput}

  @asker "ou_alice"
  @outsider "ou_mallory"

  # B's Feishu or Lark connect and the delivery into A's Router, scripted;
  # B's Task is real.
  defmodule AskClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    defdelegate get_group(group_id), to: BridgeForTeams.Salix.Erpc

    defdelegate create_cross_swarm_ask_task_conversation(group, router, attrs, context),
      to: BridgeForTeams.Salix.Erpc

    def memory_writers_overview(_tenant_id, _group_id) do
      %{provider: provider, connect_id: connect_id, leads: leads} = Process.get(:b_connect)

      {:ok,
       %{
         "connects" => [%{"connect_id" => connect_id, "provider" => provider}],
         "lead_principals" => Enum.map(leads, &"provider_user|#{connect_id}|#{&1}")
       }}
    end

    def data_policy_people(_tenant_id, _group_id, _connect_id, email) do
      case Map.get(Process.get(:directory, %{}), email) do
        nil -> {:ok, []}
        open_id -> {:ok, [%{"id" => open_id, "email" => email}]}
      end
    end

    def send_cross_swarm_ask_card(_tenant_id, _group_id, connect_id, open_id, view) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:card, connect_id, open_id, view})
      {:ok, "om_" <> open_id}
    end

    def update_cross_swarm_ask_card(_tenant_id, _group_id, _connect_id, message_id, view) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:card_updated, message_id, view})
      :ok
    end

    def deliver_cross_swarm_ask_reply(group_id, attrs) do
      if Process.get(:a_unreachable) do
        {:error, {:group, :not_found}}
      else
        SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:delivered, group_id, attrs})
        {:ok, :queued}
      end
    end
  end

  setup %{conn: conn} do
    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})

    [sales, support] =
      for name <- ["Sales", "Support"] do
        {:ok, project} =
          CanonicalAgentClient.create_provisioned_project(org.id, %{
            "name" => name,
            "slug" => "#{String.downcase(name)}-#{uniq()}"
          })

        project
      end

    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, AskClient)
    group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)

    on_exit(fn ->
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)

      if group_context,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, group_context),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    end)

    # Support's lead, on Support's Feishu connect.
    lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")
    {:ok, _} = Memberships.put_project_member(support.id, lead.id, "admin")
    connect_id = "imc_support_#{uniq()}"

    Process.put(:directory, %{String.downcase(lead.email) => "ou_lead"})
    Process.put(:b_connect, %{provider: "feishu", connect_id: connect_id, leads: ["ou_lead"]})

    %{
      conn: conn,
      owner: owner,
      org: org,
      sales: sales,
      support: support,
      lead: lead,
      lead_conn: log_in_user(build_conn(), lead),
      b_connect: %{
        "provider" => "feishu",
        "tenant_id" => org.salix_tenant_id,
        "group_id" => support.salix_group_id,
        "connect_id" => connect_id
      }
    }
  end

  describe "who may ask" do
    test "a Swarm takes no question until its lead turns asks on", ctx do
      %{sales: sales, support: support, lead_conn: lead_conn, org: org} = ctx

      assert Repo.get!(Project, support.id).cross_swarm_ask_enabled == false
      assert Jason.decode!(Tool.list_departments(%{}, tool_ctx(sales)))["departments"] == []

      error = assert_raise RuntimeError, fn -> ask!(sales, support) end
      assert error.message =~ "target_not_accepting"
      assert asks(support) == []
      refute_received {:card, _, _, _}

      assert %{"enabled" => true, "reply_mode" => "lead_approval"} =
               put_settings!(lead_conn, org, support, %{"enabled" => true})

      assert [%{"project_id" => id, "name" => "Support"}] =
               Jason.decode!(Tool.list_departments(%{}, tool_ctx(sales)))["departments"]

      assert id == support.id
    end

    test "only a lead or an owner reads or changes a Swarm's settings", ctx do
      %{org: org, support: support, conn: owner_conn} = ctx
      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "admin")
      member_conn = log_in_user(build_conn(), member)

      assert %{"error" => %{"code" => "project_not_found"}} =
               member_conn
               |> patch(settings_path(org, support), %{"enabled" => true})
               |> json_response(404)

      assert %{"enabled" => true} = put_settings!(owner_conn, org, support, %{"enabled" => true})

      for kind <- ["cxo", "privacy"] do
        restricted = restricted_project!(org, kind)

        assert %{"error" => %{"code" => "project_not_found"}} =
                 owner_conn
                 |> patch(settings_path(org, restricted), %{"enabled" => true})
                 |> json_response(404)
      end
    end

    test "cxo, privacy and other organizations' Swarms are neither sources nor targets", ctx do
      %{org: org, sales: sales, support: support, conn: conn} = ctx
      put_settings!(conn, org, support, %{"enabled" => true})

      for kind <- ["cxo", "privacy"] do
        restricted = restricted_project!(org, kind)
        Repo.update_all(where(Project, id: ^restricted.id), set: [cross_swarm_ask_enabled: true])

        assert {:error, :target_unreachable} = CrossSwarmAsks.ask(request(sales, restricted))
        assert {:error, :source_not_eligible} = CrossSwarmAsks.ask(request(restricted, support))
      end

      other_org = org_fixture()

      {:ok, foreign} =
        CanonicalAgentClient.create_provisioned_project(other_org.id, %{
          "name" => "Foreign",
          "slug" => "foreign-#{uniq()}"
        })

      Repo.update_all(where(Project, id: ^foreign.id), set: [cross_swarm_ask_enabled: true])

      # Another organization's Swarm and an id that names nothing answer alike.
      assert {:error, :target_unreachable} = CrossSwarmAsks.ask(request(sales, foreign))

      assert {:error, :target_unreachable} =
               CrossSwarmAsks.ask(
                 request(sales, %{support | id: "00000000-0000-4000-8000-000000000001"})
               )

      assert {:error, :target_unreachable} = CrossSwarmAsks.ask(request(sales, sales))
      assert Repo.aggregate(CrossSwarmAsk, :count) == 0
    end

    test "with A's whitelist on, only a listed person's own message asks", ctx do
      %{org: org, sales: sales, support: support, conn: conn} = ctx
      put_settings!(conn, org, support, %{"enabled" => true})

      {:ok, _} =
        Salix.Control.Groups.update(sales.salix_group_id, %{
          "inbound_whitelist" => %{
            "restricted" => true,
            "members" => ["provider_user|imc_sales|#{@asker}"]
          }
        })

      error =
        assert_raise RuntimeError, fn -> ask!(sales, support, origin: origin(@outsider)) end

      assert error.message =~ "inbound whitelist"
      assert asks(support) == []

      assert %{"ask_id" => _} = ask!(sales, support)
      assert [%CrossSwarmAsk{source_requester_principal: principal}] = asks(support)
      assert principal == "provider_user|imc_sales|#{@asker}"
    end

    test "a product notice, a schedule or a bot asks nothing, whitelist or not", ctx do
      %{org: org, sales: sales, support: support, conn: conn} = ctx
      put_settings!(conn, org, support, %{"enabled" => true})

      for actor <- ["provider_system"] do
        error =
          assert_raise RuntimeError, fn ->
            ask!(sales, support, origin: Map.put(origin(@asker), "source_actor_type", actor))
          end

        assert error.message =~ "only for a person's own message"
      end

      schedule =
        SalixAgent.Principal.schedule_origin("sch_1", "provider_user|imc_sales|#{@asker}")

      error =
        assert_raise RuntimeError, fn ->
          ask!(sales, support, origin: schedule, source: "schedule:sch_1:1")
        end

      assert error.message =~ "only for a person's own message"
      assert asks(support) == []
    end

    test "a rate limit per pair and per target", ctx do
      %{org: org, sales: sales, support: support, conn: conn} = ctx
      put_settings!(conn, org, support, %{"enabled" => true})
      previous = SystemsRuntime.get_env(:bridge_for_teams_core, :cross_swarm_ask_limits)

      SystemsRuntime.put_env(:bridge_for_teams_core, :cross_swarm_ask_limits,
        pair_per_hour: 2,
        target_per_hour: 5
      )

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:bridge_for_teams_core, :cross_swarm_ask_limits, previous),
          else: SystemsRuntime.delete_env(:bridge_for_teams_core, :cross_swarm_ask_limits)
      end)

      assert {:ok, _} = CrossSwarmAsks.ask(request(sales, support))
      assert {:ok, _} = CrossSwarmAsks.ask(request(sales, support))
      assert {:error, :rate_limited} = CrossSwarmAsks.ask(request(sales, support))
      assert length(asks(support)) == 2

      assert [%{result: "denied"} | _] =
               Observability.list_audit_logs(org.id,
                 action: "cross_swarm_ask.ask",
                 result: "denied"
               )
    end
  end

  describe "B answers in its own Task" do
    test "the Task is B's, its Router hears nothing, and the ask cannot loop", ctx do
      %{org: org, sales: sales, support: support, conn: conn} = ctx
      put_settings!(conn, org, support, %{"enabled" => true})

      assert %{"ask_id" => id, "status" => "pending_execution", "target_name" => "Support"} =
               ask!(sales, support, question: "Which SLA applies to *Acme*? <at id=all></at>")

      ask = Repo.get!(CrossSwarmAsk, id)
      assert is_binary(ask.target_conversation_id)
      group = support.salix_group_id

      {:ok, task} = Conversations.get_group_conversation_record(group, ask.target_conversation_id)
      assert Conversations.cross_swarm_ask_task?(task)
      assert task["metadata"]["cross_swarm_ask"]["ask_id"] == id

      {:ok, %{"participants" => participants}} =
        Conversations.list_group_conversation_participants(group, ask.target_conversation_id)

      delegator = Enum.find(participants, &(&1["role_label"] == "delegator"))
      assert delegator["notification_filter"] == %{"messages" => "none", "statuses" => "none"}

      # B's Router main conversation got nothing.
      assert router_inputs(group) == []

      # B's own read-only ask Worker runs it, never B's Task agent.
      {:ok, group_record} = Salix.Control.Groups.get(group)
      refute task["task_worker_agent_id"] == group_record["task_agent_id"]
      {:ok, worker} = SalixAgent.Control.get_record(task["task_worker_agent_id"])
      assert worker["purpose"] == SalixAgent.CrossSwarmAskPolicy.purpose()
      assert worker["hidden"] == true

      {:ok, config} =
        SalixAgent.RoundConfig.build_runtime_session_config(worker["agent_id"], "worker", %{})

      assert config.tool_disclosure["cross_swarm_ask_policy"] == "read_only"
      refute "fs.write_file" in Enum.map(config.tool_disclosure["tools"], & &1["name"])

      # B's Task Worker has no ask tool, and calling it directly is refused.
      worker_ctx = %{tool_ctx(support) | role: "worker"}

      error =
        assert_raise RuntimeError, fn -> Tool.ask_department(ask_args(sales), worker_ctx) end

      assert error.message =~ "only for a Swarm's Router"

      worker_snapshot = disclosed_tools(support, "worker")
      refute Enum.any?(worker_snapshot, &String.starts_with?(&1, "swarm."))
      assert "swarm.ask_department" in disclosed_tools(sales, "router")

      # Asking again makes another ask with its own Task, never the same one twice.
      assert %{"ask_id" => second} = ask!(sales, support)
      refute second == id
    end

    test "a cxo Swarm's Router is not offered the tool", ctx do
      %{org: org} = ctx

      {:ok, cxo} =
        CanonicalAgentClient.create_provisioned_project(
          org.id,
          %{"name" => "CXO", "slug" => "cxo-#{uniq()}"},
          kind: "cxo"
        )

      refute Enum.any?(disclosed_tools(cxo, "router"), &String.starts_with?(&1, "swarm."))

      error = assert_raise RuntimeError, fn -> Tool.list_departments(%{}, tool_ctx(cxo)) end
      assert error.message =~ "not available in this Swarm"
    end
  end

  describe "lead approval (default)" do
    setup ctx do
      put_settings!(ctx.conn, ctx.org, ctx.support, %{"enabled" => true})
      :ok
    end

    test "the draft waits for a lead; a forged, foreign or former lead's press decides nothing",
         ctx do
      %{sales: sales, support: support, lead: lead, b_connect: connect} = ctx
      %{"ask_id" => id} = ask!(sales, support)
      answer!(support, id, "Gold SLA: 4 hours. **Bold** [link](https://evil.example)")

      assert %CrossSwarmAsk{status: "pending_approval"} = Repo.get!(CrossSwarmAsk, id)
      refute_received {:delivered, _, _}
      connect_id = connect["connect_id"]
      assert_received {:card, ^connect_id, "ou_lead", view}
      assert view["source_name"] == "Sales"
      assert view["card_approvable"] == true
      assert view["draft"] =~ "Gold SLA"

      # A press from someone the card was not sent to, a forwarded card, and
      # a press on another connect decide nothing.
      for {operator, message, on} <- [
            {"ou_stranger", "om_ou_lead", connect},
            {"ou_lead", "om_forwarded", connect},
            {"ou_lead", "om_ou_lead", %{connect | "connect_id" => "imc_other"}}
          ] do
        assert {:ok, %{"toast" => %{"type" => "error"}}} =
                 press("feishu", on, operator, message, id, "approve")
      end

      # The lead loses the grant after the card went out.
      {:ok, _} = Memberships.put_project_member(support.id, lead.id, "user")

      assert {:ok, %{"toast" => %{"type" => "error"}}} =
               press("feishu", connect, "ou_lead", "om_ou_lead", id, "approve")

      assert %CrossSwarmAsk{status: "pending_approval"} = Repo.get!(CrossSwarmAsk, id)
      refute_received {:delivered, _, _}
    end

    for provider <- ~w(feishu lark) do
      test "#{provider}: approve sends the answer back once; a reject sends nothing", ctx do
        %{sales: sales, support: support, b_connect: connect, lead: lead} = ctx
        provider = unquote(provider)
        connect = %{connect | "provider" => provider}
        Process.put(:b_connect, %{Process.get(:b_connect) | provider: provider})

        %{"ask_id" => id} = ask!(sales, support)
        answer!(support, id, "Gold SLA: 4 hours.")
        assert_received {:card, _connect, "ou_lead", _view}

        assert {:ok, %{"toast" => %{"type" => "success"}, "card" => %{"data" => card}}} =
                 press(provider, connect, "ou_lead", "om_ou_lead", id, "approve")

        assert Jason.encode!(card) =~ "ou_lead"
        sales_group = sales.salix_group_id
        assert_received {:delivered, ^sales_group, delivered}
        assert delivered["outcome"] == "delivered"
        assert delivered["answer"] == "Gold SLA: 4 hours."
        assert delivered["reply_context"]["chat_id"] == "oc_sales"

        ask = Repo.get!(CrossSwarmAsk, id)
        assert ask.status == "delivered"
        assert ask.decided_by_user_id == lead.id
        assert ask.source_notified_at

        # Pressing again, or rejecting now, sends nothing more.
        for decision <- ["approve", "reject"] do
          assert {:ok, %{"card" => _}} =
                   press(provider, connect, "ou_lead", "om_ou_lead", id, decision)
        end

        refute_received {:delivered, _, _}
        assert Repo.get!(CrossSwarmAsk, id).status == "delivered"

        # A rejected answer never leaves B: A hears only that none will come.
        %{"ask_id" => rejected} = ask!(sales, support)
        answer!(support, rejected, "Internal pricing sheet: ...")

        assert {:ok, %{"toast" => %{"type" => "success"}}} =
                 press(provider, connect, "ou_lead", "om_ou_lead", rejected, "reject")

        assert_received {:delivered, ^sales_group, notice}
        assert notice["outcome"] == "rejected"
        assert notice["answer"] == ""
        refute inspect(notice) =~ "Internal pricing"
      end
    end

    test "a draft too long for the card is approved only through the API", ctx do
      %{sales: sales, support: support, org: org, lead_conn: lead_conn, b_connect: connect} =
        ctx

      %{"ask_id" => id} = ask!(sales, support)
      answer!(support, id, String.duplicate("Long answer. ", 200) <> "The end.")
      assert_received {:card, _connect, "ou_lead", %{"card_approvable" => false}}

      assert {:ok, %{"toast" => %{"type" => "error"}}} =
               press("feishu", connect, "ou_lead", "om_ou_lead", id, "approve")

      assert Repo.get!(CrossSwarmAsk, id).status == "pending_approval"
      refute_received {:delivered, _, _}

      assert %{"status" => "pending_approval", "card_approvable" => false} =
               lead_conn |> get(asks_path(org, support, "/#{id}")) |> json_response(200) |> ask()

      assert %{"status" => "delivered"} =
               lead_conn
               |> post(asks_path(org, support, "/#{id}/approve"))
               |> json_response(200)
               |> ask()

      assert_received {:delivered, _group, %{"outcome" => "delivered", "answer" => answer}}
      assert answer =~ "The end."

      assert %{"error" => %{"code" => "invalid_state"}} =
               lead_conn |> post(asks_path(org, support, "/#{id}/reject")) |> json_response(409)
    end

    test "only B's lead or an owner sees or decides B's asks", ctx do
      %{sales: sales, support: support, org: org} = ctx
      %{"ask_id" => id} = ask!(sales, support)
      answer!(support, id, "Gold SLA.")

      sales_lead = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, sales_lead.id, "member")
      {:ok, _} = Memberships.put_project_member(sales.id, sales_lead.id, "admin")
      other = log_in_user(build_conn(), sales_lead)

      for {method, path} <- [
            {:get, asks_path(org, support)},
            {:get, asks_path(org, support, "/#{id}")},
            {:post, asks_path(org, support, "/#{id}/approve")}
          ] do
        assert %{"error" => %{"code" => "project_not_found"}} =
                 other |> dispatch_request(method, path) |> json_response(404)
      end

      assert Repo.get!(CrossSwarmAsk, id).status == "pending_approval"

      assert %{"asks" => [%{"id" => ^id, "source_name" => "Sales"} = listed]} =
               ctx.conn |> get(asks_path(org, support)) |> json_response(200) |> data()

      refute Map.has_key?(listed, "source_requester_principal")
      refute Map.has_key?(listed, "source_reply_context")
    end
  end

  describe "auto reply, failure and audit" do
    test "auto_reply sends the answer back at once", ctx do
      %{sales: sales, support: support, org: org, lead_conn: lead_conn} = ctx

      put_settings!(lead_conn, org, support, %{"enabled" => true, "reply_mode" => "auto_reply"})
      %{"ask_id" => id} = ask!(sales, support)
      answer!(support, id, "Gold SLA.")

      assert %CrossSwarmAsk{status: "delivered", reply_mode: "auto_reply"} =
               Repo.get!(CrossSwarmAsk, id)

      assert_received {:delivered, _group, %{"outcome" => "delivered", "answer" => "Gold SLA."}}
      refute_received {:card, _, _, _}
    end

    test "turning asks off while a Task runs fails the ask without its text", ctx do
      %{sales: sales, support: support, org: org, lead_conn: lead_conn} = ctx
      put_settings!(lead_conn, org, support, %{"enabled" => true})
      %{"ask_id" => id} = ask!(sales, support)
      put_settings!(lead_conn, org, support, %{"enabled" => false})
      answer!(support, id, "Secret.")

      assert %CrossSwarmAsk{status: "failed", failure_reason: "target_not_eligible"} =
               Repo.get!(CrossSwarmAsk, id)

      assert_received {:delivered, _group, %{"outcome" => "failed", "answer" => ""}}
    end

    test "both sides get audit rows that name only the ask", ctx do
      %{sales: sales, support: support, org: org, conn: conn} = ctx
      put_settings!(conn, org, support, %{"enabled" => true, "reply_mode" => "auto_reply"})
      question = "What does the secret onboarding plan say?"
      %{"ask_id" => id} = ask!(sales, support, question: question)
      answer!(support, id, "The plan says: secret things.")

      rows =
        Observability.list_audit_logs(org.id, resource_type: "cross_swarm_ask")
        |> Enum.filter(&(&1.resource_id == id))

      sides = Enum.group_by(rows, & &1.metadata["side"])
      assert Enum.map(sides["source"], & &1.metadata["project_id"]) |> Enum.uniq() == [sales.id]
      assert Enum.map(sides["target"], & &1.metadata["project_id"]) |> Enum.uniq() == [support.id]

      assert Enum.sort(Enum.map(sides["source"], & &1.action)) ==
               ["cross_swarm_ask.ask", "cross_swarm_ask.deliver"]

      refute inspect(rows) =~ "secret"
    end
  end

  describe "expiry, recipients and limits" do
    setup ctx do
      put_settings!(ctx.conn, ctx.org, ctx.support, %{"enabled" => true})
      :ok
    end

    test "a Task that does not answer in time fails the ask; its late answer sends nothing",
         ctx do
      %{sales: sales, support: support} = ctx
      %{"ask_id" => id} = ask!(sales, support)
      expire_now!(id)

      assert CrossSwarmAsks.expire_due() == 1

      assert %CrossSwarmAsk{status: "failed", failure_reason: "expired"} =
               Repo.get!(CrossSwarmAsk, id)

      assert_received {:delivered, _group, %{"outcome" => "failed", "answer" => ""}}

      answer!(support, id, "Late secret answer.")
      assert Repo.get!(CrossSwarmAsk, id).status == "failed"
      refute_received {:delivered, _, _}
      refute_received {:card, _, _, _}
    end

    test "a lead who does not decide in time: the ask expires and a late approve is refused",
         ctx do
      %{sales: sales, support: support, org: org, lead_conn: lead_conn, b_connect: connect} =
        ctx

      %{"ask_id" => id} = ask!(sales, support)
      answer!(support, id, "Gold SLA.")
      assert_received {:card, _connect, "ou_lead", _view}
      assert %CrossSwarmAsk{expires_at: %DateTime{}} = Repo.get!(CrossSwarmAsk, id)

      # The time ran out before the sweep came by: the press expires it.
      expire_now!(id)

      assert {:ok, %{"card" => %{"data" => card}}} =
               press("feishu", connect, "ou_lead", "om_ou_lead", id, "approve")

      assert Jason.encode!(card) =~ "这条提问已不能处理"

      assert %CrossSwarmAsk{status: "failed", failure_reason: "expired"} =
               Repo.get!(CrossSwarmAsk, id)

      assert_received {:delivered, _group, %{"outcome" => "failed", "answer" => ""}}

      assert %{"error" => %{"code" => "invalid_state"}} =
               lead_conn |> post(asks_path(org, support, "/#{id}/approve")) |> json_response(409)

      refute_received {:delivered, _, _}

      # The sweep expires a pending answer too.
      %{"ask_id" => second} = ask!(sales, support)
      answer!(support, second, "Gold SLA.")
      expire_now!(second)
      assert CrossSwarmAsks.expire_due() == 1
      assert Repo.get!(CrossSwarmAsk, second).failure_reason == "expired"
      assert_received {:card_updated, "om_ou_lead", %{"status" => "failed"}}
    end

    test "no lead to ask on a card is recorded for the owners", ctx do
      %{sales: sales, support: support, org: org} = ctx
      Process.put(:directory, %{})
      %{"ask_id" => id} = ask!(sales, support)
      answer!(support, id, "Gold SLA.")

      assert %CrossSwarmAsk{status: "pending_approval", card_recipients: []} =
               Repo.get!(CrossSwarmAsk, id)

      refute_received {:card, _, _, _}

      assert [%{metadata: %{"project_id" => project_id}} | _] =
               Observability.list_audit_logs(org.id,
                 action: "cross_swarm_ask.approval_card_no_recipients"
               )
               |> Enum.filter(&(&1.metadata["side"] == "target"))

      assert project_id == support.id
    end

    test "one person cannot use up the target's hour", ctx do
      %{sales: sales, support: support} = ctx
      previous = SystemsRuntime.get_env(:bridge_for_teams_core, :cross_swarm_ask_limits)

      SystemsRuntime.put_env(:bridge_for_teams_core, :cross_swarm_ask_limits,
        requester_per_hour: 1
      )

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:bridge_for_teams_core, :cross_swarm_ask_limits, previous),
          else: SystemsRuntime.delete_env(:bridge_for_teams_core, :cross_swarm_ask_limits)
      end)

      assert {:ok, _} = CrossSwarmAsks.ask(request(sales, support))
      assert {:error, :rate_limited} = CrossSwarmAsks.ask(request(sales, support))

      other =
        Map.put(request(sales, support), "requester_principal", "provider_user|imc_sales|ou_bob")

      assert {:ok, _} = CrossSwarmAsks.ask(other)
    end

    test "telling A stops after a bounded number of tries", ctx do
      %{sales: sales, support: support, org: org, lead_conn: lead_conn} = ctx
      put_settings!(lead_conn, org, support, %{"reply_mode" => "auto_reply"})
      Process.put(:a_unreachable, true)
      %{"ask_id" => id} = ask!(sales, support)
      answer!(support, id, "Gold SLA.")

      results = for _try <- 1..20, do: CrossSwarmAsks.progress(id)
      assert {:error, {:transient, :source_delivery_failed}} = hd(results)
      assert List.last(results) == {:ok, :source_delivery_abandoned}
      assert Repo.get!(CrossSwarmAsk, id).source_notified_at == nil

      assert [_ | _] =
               Observability.list_audit_logs(org.id,
                 action: "cross_swarm_ask.source_delivery_abandoned"
               )
    end
  end

  # ---- helpers ----

  defp expire_now!(id) do
    past = DateTime.add(SystemsClock.utc_now(), -1, :second)
    Repo.update_all(where(CrossSwarmAsk, id: ^id), set: [expires_at: past])
  end

  # B's Worker publishes its answer and the Task goes into review, through
  # B's Task's own actor: the status publication settles the ask.
  defp answer!(project, ask_id, text) do
    ask = Repo.get!(CrossSwarmAsk, ask_id)
    group = project.salix_group_id
    conversation_id = ask.target_conversation_id
    {:ok, task} = Conversations.get_group_conversation_record(group, conversation_id)
    worker = task["task_worker_agent_id"]

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group, conversation_id)

    participant =
      Enum.find(participants, &(&1["actor_type"] == "agent" and &1["agent_id"] == worker))

    {:ok, _} =
      SalixIM.ConversationServer.append_group_conversation_message(group, conversation_id, %{
        "kind" => "message",
        "participant_id" => participant["participant_id"],
        "actor_type" => "agent",
        "agent_id" => worker,
        "content" => [%{"type" => "text", "text" => text}],
        "idempotency_key" => "answer-#{uniq()}"
      })

    {:ok, task} = Conversations.get_group_conversation_record(group, conversation_id)
    {:ok, owner} = ConversationPlacement.ensure_started(group, conversation_id)

    # The Task's Worker watch saw its Worker stop after that result: the
    # silent-Router Task goes into review by itself, from inside the watch.
    {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
    test = SystemsRuntime.Proc.self()

    :sys.replace_state(watch, fn state ->
      result = SalixIM.ConversationActor.child_result_ready(owner, task["message_tail_seq"])
      SystemsRuntime.Proc.send(test, {:review, result})
      state
    end)

    assert_received {:review, {:ok, "ready_for_review"}}

    # The settlement's side effects run from the outbox.
    CrossSwarmAsks.progress(ask_id)
    :ok
  end

  defp ask!(source, target, opts \\ []) do
    origin = Keyword.get(opts, :origin, origin(@asker))
    source_id = Keyword.get(opts, :source, "om_ask_#{uniq()}")
    origin = Map.put(origin, "source_message_id", source_id)

    ctx =
      tool_ctx(source)
      |> Map.merge(%{
        source_message_ids: [source_id],
        trusted_origin: origin,
        trusted_origins: [origin]
      })

    args = ask_args(target, Keyword.get(opts, :question, "Which SLA applies to Acme?"))
    Jason.decode!(Tool.ask_department(args, ctx))
  end

  defp ask_args(target, question \\ "Which SLA applies?"),
    do: %{"project_id" => target.id, "question" => question}

  defp request(source, target) do
    org = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.Organization, source.org_id)

    %{
      "tenant_id" => org.salix_tenant_id,
      "group_id" => source.salix_group_id,
      "target_project_id" => target.id,
      "question" => "Which SLA applies?",
      "requester_principal" => "provider_user|imc_sales|#{@asker}",
      "reply_context" => %{"provider" => "feishu", "chat_id" => "oc_sales"}
    }
  end

  defp tool_ctx(project) do
    org = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.Organization, project.org_id)
    origin = Map.put(origin(@asker), "source_message_id", "om_list")

    %{
      role: "router",
      agent_id: router(project),
      tenant_id: org.salix_tenant_id,
      group_id: project.salix_group_id,
      source_message_ids: ["om_list"],
      trusted_origin: origin,
      trusted_origins: [origin]
    }
  end

  defp origin(open_id) do
    %{
      "provider" => "feishu",
      "source_actor_type" => "provider_user",
      "principal_ref" => %{"connect_id" => "imc_sales", "subject_id" => open_id},
      "provider_context" => %{
        "connect_id" => "imc_sales",
        "chat_id" => "oc_sales",
        "chat_type" => "group",
        "message_id" => "om_sales_1"
      }
    }
  end

  defp disclosed_tools(project, role) do
    org = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.Organization, project.org_id)
    {:ok, group} = Salix.Control.Groups.get(project.salix_group_id)

    SalixAgent.ToolDisclosure.materialize(
      role,
      :internal,
      SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        cross_swarm_ask: role == "router" and Tool.standard_swarm?(group)
      })
    )
    |> Map.fetch!("tools")
    |> Enum.map(& &1["name"])
  end

  defp router_inputs(group_id) do
    {:ok, conversation} = RouterConversationInput.ensure(group_id)

    {:ok, messages} =
      Conversations.list_group_conversation_messages(
        group_id,
        conversation["conversation_id"],
        limit: 100
      )

    Enum.filter(messages, &is_map(&1["agent_input"]))
  end

  defp press(provider, connect, operator, message_id, ask_id, decision) do
    SalixIM.CrossSwarmAskCards.decide(provider, connect, %{
      "schema" => "2.0",
      "header" => %{"event_id" => "ev_#{uniq()}", "event_type" => "card.action.trigger"},
      "event" => %{
        "operator" => %{"open_id" => operator},
        "action" => %{
          "tag" => "button",
          "value" => %{"cft_cross_swarm_ask" => true, "ask_id" => ask_id, "decision" => decision}
        },
        "context" => %{"open_message_id" => message_id}
      }
    })
  end

  defp put_settings!(conn, org, project, body) do
    conn
    |> patch(settings_path(org, project), body)
    |> json_response(200)
    |> data()
    |> Map.fetch!("settings")
  end

  defp asks(project),
    do: Repo.all(from(a in CrossSwarmAsk, where: a.target_project_id == ^project.id))

  defp restricted_project!(org, kind) do
    Repo.insert!(%Project{
      org_id: org.id,
      name: "#{kind} #{uniq()}",
      slug: "#{kind}-#{uniq()}",
      kind: kind,
      salix_group_id: SalixStore.Ids.new_group_id(org.salix_tenant_id)
    })
  end

  defp router(project) do
    {:ok, %{"router_agent_id" => router}} = Salix.Control.Groups.get(project.salix_group_id)
    router
  end

  defp dispatch_request(conn, :get, path), do: get(conn, path)
  defp dispatch_request(conn, :post, path), do: post(conn, path)

  defp settings_path(org, project), do: asks_path(org, project, "/settings")

  defp asks_path(org, project, rest \\ ""),
    do: "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/cross-swarm-asks#{rest}"

  defp data(%{"data" => data}), do: data
  defp ask(body), do: body |> data() |> Map.fetch!("ask")
  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])
end
