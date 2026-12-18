defmodule BridgeForTeamsWeb.OperatorDigestBriefingTest do
  @moduledoc """
  Retired AI colleague daily briefing: `OperatorAudience.authorize_outbound/6`
  blocks external IM writes on digest turns (allowing reads and human turns),
  and `swarm.slack_lead_briefing` refuses `send` and `set_enabled`.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Memberships, Operators, Repo}
  alias BridgeForTeams.Operators.DigestBriefing
  alias BridgeForTeams.Salix.Erpc
  alias BridgeForTeams.Schema.Agent, as: BftAgent
  alias BridgeForTeams.Schema.Project
  alias BridgeForTeams.TestSupport.{CanonicalAgentClient, OperatorFixture}
  alias SalixAgent.Tools.OperatorLeadBriefing, as: Tool
  alias SalixCluster.Schedules
  alias SalixIM.OperatorAudience

  @connect "imc_slack_briefing"
  @workspace_id "T_BRIEFING"
  @lead_slack_id "U_LEAD_01"

  defmodule InternalLeadSlackPlug do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      body =
        if String.ends_with?(conn.request_path, "/users.info") do
          %{
            "ok" => true,
            "user" => %{
              "id" => "U_LEAD_01",
              "team_id" => "T_BRIEFING",
              "is_restricted" => false,
              "is_ultra_restricted" => false,
              "is_stranger" => false,
              "deleted" => false
            }
          }
        else
          if pid = :persistent_term.get({__MODULE__, :owner}, nil),
            do: send(pid, {:slack_request, conn.request_path})

          %{"ok" => true}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule RecordingLLM do
    @behaviour SalixAgent.LLM
    @moduledoc false

    def set_owner(pid), do: :persistent_term.put({__MODULE__, :owner}, pid)
    def clear_owner, do: :persistent_term.erase({__MODULE__, :owner})

    @impl true
    def complete(messages, tools) do
      notify(messages)
      SalixAgent.LLM.Mock.complete(messages, tools)
    end

    @impl true
    def complete_stream(messages, tools, on_delta) do
      notify(messages)
      SalixAgent.LLM.Mock.complete_stream(messages, tools, on_delta)
    end

    @impl true
    def complete_stream(messages, tools, on_delta, opts) do
      notify(messages)
      SalixAgent.LLM.Mock.complete_stream(messages, tools, on_delta, opts)
    end

    defp notify(messages) do
      if pid = :persistent_term.get({__MODULE__, :owner}, nil),
        do: send(pid, {:recording_llm_messages, messages})
    end
  end

  setup %{conn: conn} do
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM schedule_runs) DELETE FROM schedules")
    %{user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")

    project =
      OperatorFixture.existing!(org, owner, %{
        "name" => "Triage colleague",
        "lead_user_id" => lead.id
      })

    CanonicalAgentClient.drain()
    :ok = Operators.enqueue_sync(project)
    CanonicalAgentClient.drain()
    project = Repo.get!(Project, project.id)
    router = Repo.get_by!(BftAgent, project_id: project.id, role: "router", slot: "router")

    %{org: org, project: project, router_id: router.salix_agent_id}
  end

  test "authorize_outbound blocks digest writes across providers; reads and human turns pass",
       %{org: org, project: project, router_id: router_id} do
    prev_base = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    slack_base = SalixIM.TestSupport.BanditServer.serve_shared_plug!(InternalLeadSlackPlug)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, slack_base)

    schedule_id = Operators.schedule_id(project, "digest")

    {:ok, _} =
      Erpc.create_schedule(%{
        "id" => schedule_id,
        "agent_id" => router_id,
        "name" => "Daily review",
        "cron" => "0 20 * * 1-5",
        "timezone" => "UTC",
        "prompt" => "Daily review."
      })

    on_exit(fn ->
      Erpc.delete_schedule(schedule_id)

      if prev_base,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, prev_base),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)

    {:ok, schedule} = Schedules.get(schedule_id)
    now_ms = DateTime.to_unix(~U[2027-01-08 18:00:00Z], :millisecond)
    {:ok, origin} = DigestBriefing.seal_schedule(schedule_id, schedule, now_ms)

    scope = %{
      tenant_id: org.salix_tenant_id,
      group_id: project.salix_group_id,
      agent_id: router_id
    }

    connect = %{
      "id" => @connect,
      "tenant_id" => org.salix_tenant_id,
      "group_id" => project.salix_group_id,
      "provider" => "slack",
      "workspace_id" => @workspace_id,
      "team_id" => @workspace_id,
      "bot_user_id" => "U_BOT_SELF",
      "oauth_completed_at" => 1_700_000_000_000,
      "bot_token" => "xoxb-test-token"
    }

    digest_ctx = %{
      activation_source_message_ids: ["schedule:#{schedule_id}:#{now_ms}"],
      source_message_ids: ["schedule:#{schedule_id}:#{now_ms}"],
      trusted_origins: [origin]
    }

    for {provider, api, params} <- [
          {"slack", "slack.post_message", %{"channel" => "C1", "text" => "nudge"}},
          {"slack", "slack.send_dm", %{"user_id" => @lead_slack_id, "text" => "report"}},
          {"feishu", "feishu.send_message", %{"chat_id" => "oc_1", "text" => "report"}},
          {"lark", "lark.send_message", %{"chat_id" => "oc_1", "text" => "report"}}
        ] do
      assert {:error, :digest_outbound_forbidden} =
               OperatorAudience.authorize_outbound(scope, connect, provider, api, params,
                 tool_context: digest_ctx
               )
    end

    assert :ok =
             OperatorAudience.authorize_outbound(
               scope,
               connect,
               "slack",
               "slack.fetch_file",
               %{"file_id" => "F1"},
               tool_context: digest_ctx
             )

    human_ctx = %{
      activation_source_message_ids: ["slack:#{@connect}:1700000000.000100"],
      source_message_ids: ["slack:#{@connect}:1700000000.000100"],
      trusted_origins: [
        %{
          "provider" => "slack",
          "connect_id" => @connect,
          "provider_context" => %{"channel_type" => "im"},
          "source_actor_type" => "provider_user",
          "source_actor_id" => @lead_slack_id
        }
      ]
    }

    assert :ok =
             OperatorAudience.authorize_outbound(
               scope,
               connect,
               "slack",
               "slack.send_dm",
               %{"user_id" => @lead_slack_id, "text" => "normal reply"},
               tool_context: human_ctx
             )
  end

  test "retired briefing tool refuses send and set_enabled without writing", %{
    org: org,
    project: project,
    router_id: router_id
  } do
    source_id = "slack:#{@connect}:1700000000.000100"

    origin = %{
      "provider" => "slack",
      "connect_id" => @connect,
      "source_message_id" => source_id,
      "source_actor_type" => "provider_user",
      "source_actor_id" => @lead_slack_id,
      "principal_ref" => %{"connect_id" => @connect, "subject_id" => @lead_slack_id},
      "provider_context" => %{
        "connect_id" => @connect,
        "channel_type" => "im",
        "message_id" => "1700000000.000100"
      }
    }

    dm = %{
      agent_id: router_id,
      role: "router",
      tenant_id: org.salix_tenant_id,
      group_id: project.salix_group_id,
      source_message_ids: [source_id],
      activation_source_message_ids: [source_id],
      trusted_origin: origin,
      trusted_origins: [origin]
    }

    for args <- [
          %{"action" => "send", "connect_id" => @connect, "items" => [%{"kind" => "commitment"}]},
          %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true}
        ] do
      assert_raise RuntimeError, ~r/swarm\.slack_lead_briefing is retired/, fn ->
        Tool.call(args, dm)
      end
    end

    refute DigestBriefing.enabled?(project.salix_group_id, @connect)

    for key <- ["config", "receipts"] do
      assert {:error, :not_found} =
               SalixStore.CasRecord.get(
                 "ctl/operator_digest_briefing/#{project.salix_group_id}/#{@connect}/#{key}"
               )
    end
  end

  test "Schedules.fire on a Friday reaches no external IM and writes no briefing record",
       %{org: org, project: project, router_id: router_id} do
    prev =
      for {app, key} <- [
            {:salix_im, :slack_api_base_url},
            {:salix_agent, :group_context_mod},
            {:salix_agent, :operator_digest_mod},
            {:salix_agent, :llm}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    slack_base = SalixIM.TestSupport.BanditServer.serve_shared_plug!(InternalLeadSlackPlug)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, slack_base)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)
    SystemsRuntime.put_env(:salix_agent, :operator_digest_mod, Salix.Bindings.Operators)
    :persistent_term.put({InternalLeadSlackPlug, :owner}, self())

    schedule_id = Operators.schedule_id(project, "digest")

    {:ok, _} =
      Erpc.create_schedule(%{
        "id" => schedule_id,
        "agent_id" => router_id,
        "name" => "Daily review",
        "cron" => "0 20 * * 1-5",
        "timezone" => "UTC",
        "prompt" => "Daily review."
      })

    on_exit(fn ->
      Erpc.delete_schedule(schedule_id)
      RecordingLLM.clear_owner()
      :persistent_term.erase({InternalLeadSlackPlug, :owner})
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(prev, fn
        {app, key, nil} -> SystemsRuntime.delete_env(app, key)
        {app, key, val} -> SystemsRuntime.put_env(app, key, val)
      end)
    end)

    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, @connect),
        %{
          "id" => @connect,
          "connect_id" => @connect,
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "provider" => "slack",
          "workspace_id" => @workspace_id,
          "team_id" => @workspace_id,
          "bot_user_id" => "U_BOT_SELF",
          "bot_token" => "xoxb-fire-test",
          "oauth_completed_at" => now_ms,
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    {:ok, schedule} = Schedules.get(schedule_id)
    fri_ms = DateTime.to_unix(~U[2027-01-08 20:00:00Z], :millisecond)

    SalixAgent.TestSupport.configure_platform_models!()
    RecordingLLM.set_owner(self())
    SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)

    SalixAgent.LLM.Mock.script([
      {:assistant, "",
       [
         %{
           id: "tc_friday_dm",
           name: "call",
           args: %{
             "tool" => "im_api.slack.send_dm",
             "params" => %{
               "connect_id" => @connect,
               "user_id" => @lead_slack_id,
               "recipient" => "Lead",
               "text" => "Friday report"
             }
           }
         },
         %{
           id: "tc_briefing",
           name: "call",
           args: %{
             "tool" => "swarm.slack_lead_briefing",
             "params" => %{"action" => "send", "connect_id" => @connect, "items" => [%{}]}
           }
         }
       ]},
      {:final, "Done."},
      {:final, "Done."}
    ])

    assert {:ok, _} = Schedules.fire(schedule, fri_ms, now: fri_ms)

    text =
      collect_llm_text_until(
        &(&1 =~ "digest_outbound_forbidden" and &1 =~ "is retired"),
        6
      )

    assert text =~ "digest_outbound_forbidden"
    assert text =~ "swarm.slack_lead_briefing is retired"
    refute_received {:slack_request, "/chat.postMessage"}
    refute_received {:slack_request, "/conversations.open"}

    base = "ctl/operator_digest_briefing/"

    local_date =
      fri_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() |> Date.to_iso8601()

    for key <- [
          base <> "#{project.salix_group_id}/#{@connect}/config",
          base <> "#{project.salix_group_id}/#{@connect}/receipts",
          base <> "#{project.id}/claim/#{local_date}"
        ] do
      assert SalixStore.CasRecord.get(key) == {:error, :not_found}, key
    end
  end

  defp collect_llm_text_until(pred, remaining_turns, acc \\ "")
  defp collect_llm_text_until(_pred, 0, acc), do: acc

  defp collect_llm_text_until(pred, remaining_turns, acc) do
    messages =
      receive do
        {:recording_llm_messages, msgs} -> msgs
      end

    combined =
      acc <>
        "\n" <>
        Enum.map_join(messages, "\n", fn m ->
          content = Map.get(m, :content) || Map.get(m, "content") || ""
          if is_binary(content), do: content, else: inspect(content)
        end)

    if pred.(combined),
      do: combined,
      else: collect_llm_text_until(pred, remaining_turns - 1, combined)
  end
end
