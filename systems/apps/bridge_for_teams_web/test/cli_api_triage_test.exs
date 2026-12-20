defmodule BridgeForTeamsWeb.CLIAPITriageTest do
  @moduledoc """
  Unified `/v1/cli/triage/*` control-plane API tests: org admin authorization,
  cross-provider aggregation (Slack + Feishu + Lark + Telegram), connect
  auto-resolution, source/chat mutations, and text-free timeline merging.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Agents, Memberships, SwarmGovernance}
  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.CLI.Login, as: CLILogin

  defmodule Client do
    @moduledoc false

    @overridden [
      lark_suite_triage: 2,
      triage_connect_posture: 2,
      triage_list_slack_channels: 5,
      triage_set_enabled: 4,
      triage_set_channel_enabled: 5,
      triage_provision: 4,
      triage_product_activity: 4,
      page_group_agents: 3
    ]

    for {name, arity} <- BridgeForTeams.Salix.Client.behaviour_info(:callbacks),
        {name, arity} not in @overridden do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: apply(BridgeForTeams.Salix.Erpc, unquote(name), unquote(args))
    end

    def lark_suite_triage(function, request) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)
      SystemsRuntime.Proc.send(script.owner, {:group_triage, function, request})
      answer_group(function, request, script)
    end

    def triage_connect_posture(_tenant_id, group_id) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)
      SystemsRuntime.Proc.send(script.owner, {:slack_triage, :posture, group_id})

      cond do
        script[:slack_posture_error] -> {:error, :unavailable}
        group_id == script.support_group -> support_posture(script)
        true -> {:ok, []}
      end
    end

    defp support_posture(script) do
      {:ok,
       [
         %{
           connect_id: "con_slack_1",
           inbound_agent_id: script.support_router_salix_id,
           app_name: "Support Slack Bot",
           workspace_name: "Acme",
           posture_complete?: true,
           triage_enabled: false,
           provisioned?: true,
           connect_generation: "gen_1",
           approved_channel_id: "C_HELP",
           authority_valid?: true,
           channel_scope_complete?: true,
           channel_controls_available?: true,
           configured_channels: [
             %{channel_id: "C_HELP", channel_name: "help-desk", enabled: true}
           ]
         }
       ]}
    end

    def triage_list_slack_channels(_tenant, _group, connect_id, _cursor, _limit) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)
      SystemsRuntime.Proc.send(script.owner, {:slack_triage, :list_channels, connect_id})

      {:ok,
       %{
         channels: [%{id: "C_OPS", name: "ops-alerts", private?: true}],
         next_cursor: nil
       }}
    end

    def triage_set_enabled(_tenant, _group, connect_id, enabled) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)
      SystemsRuntime.Proc.send(script.owner, {:slack_triage, :set_enabled, connect_id, enabled})
      {:ok, %{connect_id: connect_id, triage_enabled: enabled}}
    end

    def triage_set_channel_enabled(_tenant, _group, connect_id, channel_id, enabled) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)

      SystemsRuntime.Proc.send(
        script.owner,
        {:slack_triage, :set_channel, connect_id, channel_id, enabled}
      )

      {:ok, %{connect_id: connect_id}}
    end

    def page_group_agents(tenant_id, group_id, opts) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)

      if group_id == script[:poison_group_id] do
        {:ok, %{items: [], next_cursor: "exceeds_500"}}
      else
        BridgeForTeams.Salix.Erpc.page_group_agents(tenant_id, group_id, opts)
      end
    end

    def triage_provision(_tenant, _group, connect_id, channel_id) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)
      SystemsRuntime.Proc.send(script.owner, {:slack_triage, :provision, connect_id, channel_id})

      case Map.get(script[:slack_provision_errors] || %{}, channel_id) do
        nil -> {:ok, %{connect_id: connect_id}}
        reason -> {:error, reason}
      end
    end

    def triage_product_activity(_tenant, _project_id, _agent_id, _opts) do
      script = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)

      intake = Map.get(script, :slack_intake, {:ok, %{items: []}})

      outcomes =
        if script[:slack_empty_outcomes] do
          []
        else
          [
            %{
              event_ref: "evt_slack_1",
              obligation_id: "obl_1",
              inserted_at_ms: 2_000_000,
              updated_at_ms: 2_000_010,
              state: :applied,
              attempts: 1,
              source: %{
                connect_id: "con_slack_1",
                channel_id: "C_HELP",
                thread_ts: "1700000000.000100",
                message_count: 2
              },
              messages: [],
              communication: %{kind: :reply, reason: nil, emoji: nil},
              effect: %{adapter: :slack, status: :applied, external_writes: 1}
            }
          ]
        end

      {:ok,
       %{
         outcomes: outcomes,
         intake: intake,
         context: [],
         follow_ups: {:ok, []},
         next_cursor: nil
       }}
    end

    defp answer_group(:overview, request, script) do
      cond do
        script[:group_overview_error] ->
          script[:group_overview_error]

        request.group_id == script.support_group ->
          {:ok,
           %{
             router_agent_id: script.support_router_salix_id,
             connects: [
               %{
                 connect_id: "con_tg_1",
                 provider: "telegram",
                 app_name: "RelayHelperBot",
                 enabled: true,
                 reads_all_messages: true,
                 chats: [%{chat_id: "-100999", chat_name: "中转站答疑群", enabled: true}]
               },
               %{
                 connect_id: "con_slack_1",
                 provider: "slack",
                 app_name: "Support Slack Bot",
                 enabled: true,
                 chats: [%{chat_id: "C_NEW", chat_name: "platform", enabled: true}]
               }
             ]
           }}

        true ->
          {:ok, %{router_agent_id: script.other_router_salix_id, connects: []}}
      end
    end

    defp answer_group(:chats, _request, _script) do
      {:ok, %{chats: [%{chat_id: "-100888", chat_name: "VIP 用户群"}], complete: true}}
    end

    defp answer_group(:set_source, request, script) do
      if script[:group_router_changed] == true and
           is_binary(request[:router_agent_id]) do
        {:error, :router_changed}
      else
        {:ok, %{enabled: false}}
      end
    end

    defp answer_group(:add_chats, %{chats: chats}, script) do
      if script[:group_add_error] do
        script[:group_add_error]
      else
        conflicts = MapSet.new(script[:conflict_chat_ids] || [])
        rejected = MapSet.new(script[:reject_chat_ids] || [])

        {conflict_chats, rest} = Enum.split_with(chats, &MapSet.member?(conflicts, &1.chat_id))
        {failed, added} = Enum.split_with(rest, &MapSet.member?(rejected, &1.chat_id))

        {:ok,
         %{
           added: Enum.map(added, & &1.chat_id),
           conflicts:
             Enum.map(conflict_chats, fn chat ->
               %{chat_id: chat.chat_id, chat_name: chat.chat_name, group_id: script.other_group}
             end),
           failed: Enum.map(failed, &%{chat_id: &1.chat_id, reason: :invalid_chat})
         }}
      end
    end

    defp answer_group(:set_chat, _request, _script), do: {:ok, %{enabled: false}}

    defp answer_group(:activity, request, script) do
      active_router = script.support_router_salix_id
      requested_router = request[:router_agent_id]

      if is_binary(requested_router) and requested_router != active_router do
        {:ok, %{router_agent_id: active_router, items: [], next_cursor: nil}}
      else
        all_items = [
          %{
            id: "ltb_tg_1",
            provider: "telegram",
            chat_id: "-100999",
            chat_name: "中转站答疑群",
            state: "applied",
            decision_kind: "reply",
            reason_code: nil,
            reaction_emoji: nil,
            task_title: nil,
            task_conversation_id: nil,
            error_code: nil,
            target_message_id: "51",
            inserted_at: ~N[2026-12-02 10:00:00.000000],
            settled_at: ~N[2026-12-02 10:00:05.000000],
            messages_json: [
              %{
                "message_id" => "51",
                "sender_name" => "Alice",
                "sent_at_ms" => 3_000_000,
                "text" => "sensitive group text must never appear"
              }
            ]
          }
        ]

        slack_items = [
          %{
            id: "sgb_slack_1",
            provider: "slack",
            chat_id: "C_NEW",
            chat_name: "platform",
            state: "applied",
            decision_kind: "delegate",
            reason_code: "investigating",
            reaction_emoji: nil,
            task_title: "Why deploys fail",
            task_conversation_id: "cnv1_task",
            error_code: nil,
            target_message_id: "1700000001.000100",
            inserted_at: ~N[2026-12-02 11:00:00.000000],
            settled_at: ~N[2026-12-02 11:00:05.000000],
            messages_json: []
          }
        ]

        items =
          (all_items ++ slack_items)
          |> Enum.filter(fn item ->
            (is_nil(request[:provider]) or item.provider == request[:provider]) and
              (is_nil(request[:kind]) or item.decision_kind == request[:kind]) and
              (is_nil(request[:chat_id]) or item.chat_id == request[:chat_id])
          end)

        {:ok,
         %{
           router_agent_id: active_router,
           items: items,
           next_cursor: script[:group_activity_next_cursor]
         }}
      end
    end
  end

  setup do
    SalixAgent.TestSupport.configure_platform_models!()
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    %{user: owner, org: org} =
      org_with_owner_fixture(org: %{slug: "acme-#{suffix}", name: "Acme #{suffix}"})

    {:ok, support} =
      BridgeForTeams.TestSupport.CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Support",
        "slug" => "support"
      })

    {:ok, other} =
      BridgeForTeams.TestSupport.CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Finance",
        "slug" => "finance"
      })

    [support_router] = Agents.list_agents(support.id) |> Enum.filter(&(&1.role == "router"))
    [other_router] = Agents.list_agents(other.id) |> Enum.filter(&(&1.role == "router"))

    {:ok, %{token: token, session: session}} = Sessions.create(owner, device: "bft-cli")
    {:ok, _grants} = CLILogin.grant_cli_session_orgs(session, [org.id], owner.id)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Client)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cli_triage_test_script, %{
      owner: SystemsRuntime.Proc.self(),
      support_group: support.salix_group_id,
      other_group: other.salix_group_id,
      support_router_salix_id: support_router.salix_agent_id,
      other_router_salix_id: other_router.salix_agent_id
    })

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)

      SystemsRuntime.delete_env(:bridge_for_teams_core, :cli_triage_test_script)
    end)

    %{
      org: org,
      support: support,
      other: other,
      owner: owner,
      token: token,
      support_router: support_router
    }
  end

  test "enforces org admin authorization", %{org: org, support: support} do
    member =
      user_fixture(
        email: "cli-triage-member-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      )

    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, %{token: member_token, session: session}} = Sessions.create(member, device: "bft-cli")
    {:ok, _grants} = CLILogin.grant_cli_session_orgs(session, [org.id], member.id)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{member_token}")
      |> get("/v1/cli/triage/status", %{"org" => org.slug, "project" => support.slug})

    assert conn.status == 403
  end

  test "under strict governance an org admin without a grant names a Swarm", %{
    org: org,
    support: support,
    owner: owner,
    token: token
  } do
    admin =
      user_fixture(
        email: "cli-triage-admin-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      )

    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, %{token: admin_token, session: admin_session}} = Sessions.create(admin, device: "bft-cli")
    {:ok, _grants} = CLILogin.grant_cli_session_orgs(admin_session, [org.id], admin.id)
    {:ok, _} = SwarmGovernance.set(org, true, actor_user_id: owner.id)

    # The org role alone is no Swarm role under the switch: no org-wide view.
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{admin_token}")
      |> get("/v1/cli/triage/status", %{"org" => org.slug})

    assert conn.status == 400
    assert %{"error" => %{"code" => "missing_project"}} = json_response(conn, 400)

    # An owner keeps the org-wide view; a Swarm the admin holds still answers.
    owner_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/v1/cli/triage/status", %{"org" => org.slug})

    assert owner_conn.status == 200

    named_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{admin_token}")
      |> get("/v1/cli/triage/status", %{"org" => org.slug, "project" => support.slug})

    assert named_conn.status == 404
  end

  test "aggregates Slack and group-chat triage status without redacting place ids", %{
    org: org,
    support: support,
    token: token
  } do
    body =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/v1/cli/triage/status", %{"org" => org.slug, "project" => support.slug})
      |> json_response(200)

    assert %{"ok" => true, "data" => data} = body
    assert data["mode"] == "triage_status"
    assert [swarm] = data["swarms"]
    assert swarm["project_id"] == support.id

    providers = Map.new(swarm["sources"], &{&1["provider"], &1})
    assert Map.keys(providers) |> Enum.sort() == ["slack", "telegram"]

    assert %{
             "connect_id" => "con_slack_1",
             "enabled" => true,
             "places" => [%{"id" => "C_NEW", "name" => "platform", "enabled" => true}]
           } = providers["slack"]

    assert %{
             "connect_id" => "con_tg_1",
             "enabled" => true,
             "reads_all_messages" => true,
             "places" => [%{"id" => "-100999", "name" => "中转站答疑群", "enabled" => true}]
           } = providers["telegram"]
  end

  test "auto-resolves connect_id for chats, enable/disable, add, and pause across Slack and Telegram",
       %{org: org, support: support, token: token} do
    # 1. List candidate chats for Telegram (with single-chat lookup id) and Slack.
    tg_chats =
      cli_get(token, "/v1/cli/triage/chats", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram",
        "id" => "-100888"
      })
      |> json_response(200)

    assert [%{"id" => "-100888", "name" => "VIP 用户群"}] = tg_chats["data"]["places"]
    assert_received {:group_triage, :chats, %{connect_id: "con_tg_1", chat_id: "-100888"}}

    slack_chats =
      cli_get(token, "/v1/cli/triage/chats", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "slack"
      })
      |> json_response(200)

    assert [%{"id" => "-100888", "name" => "VIP 用户群"}] = slack_chats["data"]["places"]
    assert_received {:group_triage, :chats, %{connect_id: "con_slack_1"}}

    # 2. Enable Slack source and pause Telegram source.
    slack_enable =
      cli_post(token, "/v1/cli/triage/source", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "slack",
        "enabled" => true
      })
      |> json_response(200)

    assert slack_enable["data"]["enabled"] == true
    assert_received {:group_triage, :set_source, %{connect_id: "con_slack_1", enabled: true}}

    tg_disable =
      cli_post(token, "/v1/cli/triage/source", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram",
        "enabled" => false
      })
      |> json_response(200)

    assert tg_disable["data"]["enabled"] == false
    assert_received {:group_triage, :set_source, %{connect_id: "con_tg_1", enabled: false}}

    # 3. Add watched places and pause one place on each provider.
    assert %{"ok" => true} =
             cli_post(token, "/v1/cli/triage/chats/add", %{
               "org" => org.slug,
               "project" => support.slug,
               "provider" => "telegram",
               "places" => [%{"id" => "-100888", "name" => "VIP 用户群"}]
             })
             |> json_response(200)

    assert_received {:group_triage, :add_chats, %{connect_id: "con_tg_1"}}

    assert %{"ok" => true} =
             cli_post(token, "/v1/cli/triage/chats/add", %{
               "org" => org.slug,
               "project" => support.slug,
               "provider" => "slack",
               "places" => [%{"id" => "C_OPS"}]
             })
             |> json_response(200)

    assert_received {:group_triage, :add_chats, %{connect_id: "con_slack_1"}}

    assert %{"ok" => true} =
             cli_post(token, "/v1/cli/triage/chat", %{
               "org" => org.slug,
               "project" => support.slug,
               "provider" => "slack",
               "id" => "C_NEW",
               "enabled" => false
             })
             |> json_response(200)

    assert_received {:group_triage, :set_chat,
                     %{connect_id: "con_slack_1", chat_id: "C_NEW", enabled: false}}

    assert %{"ok" => true} =
             cli_post(token, "/v1/cli/triage/chat", %{
               "org" => org.slug,
               "project" => support.slug,
               "provider" => "telegram",
               "id" => "-100999",
               "enabled" => false
             })
             |> json_response(200)

    assert_received {:group_triage, :set_chat,
                     %{connect_id: "con_tg_1", chat_id: "-100999", enabled: false}}
  end

  test "merges unified timeline across Slack and Telegram without leaking message text", %{
    org: org,
    support: support,
    token: token
  } do
    body =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "project" => support.slug
      })
      |> json_response(200)

    encoded = Jason.encode!(body)
    refute encoded =~ "sensitive group text must never appear"
    refute encoded =~ "[REDACTED]"

    assert [first, second] = body["data"]["items"]
    assert first["provider"] == "slack"
    assert first["place"] == %{"id" => "C_NEW", "name" => "platform"}
    assert second["provider"] == "telegram"
    assert second["place"] == %{"id" => "-100999", "name" => "中转站答疑群"}
    assert body["data"]["truncated"] == false
  end

  test "an org on Slack group triage shows, changes and reads Slack through group triage alone",
       %{org: org, support: support, token: token} do
    update_script(%{slack_group: true})
    scope = %{"org" => org.slug, "project" => support.slug}

    # One Slack source, the group-triage one, never the older engine's too.
    for filter <- [%{}, %{"provider" => "slack"}] do
      status =
        cli_get(token, "/v1/cli/triage/status", Map.merge(scope, filter))
        |> json_response(200)

      assert [swarm] = status["data"]["swarms"]

      assert [%{"connect_id" => "con_slack_1", "places" => [%{"id" => "C_NEW"}]}] =
               Enum.filter(swarm["sources"], &(&1["provider"] == "slack"))
    end

    slack = Map.put(scope, "provider", "slack")

    assert %{"data" => %{"places" => [_ | _]}} =
             cli_get(token, "/v1/cli/triage/chats", slack) |> json_response(200)

    assert_received {:group_triage, :chats, %{connect_id: "con_slack_1"}}

    assert %{"ok" => true} =
             cli_post(token, "/v1/cli/triage/source", Map.put(slack, "enabled", true))
             |> json_response(200)

    assert_received {:group_triage, :set_source, %{connect_id: "con_slack_1", enabled: true}}

    assert %{"ok" => true} =
             cli_post(
               token,
               "/v1/cli/triage/chats/add",
               Map.put(slack, "places", [%{"id" => "C_OPS"}])
             )
             |> json_response(200)

    assert_received {:group_triage, :add_chats, %{connect_id: "con_slack_1"}}

    assert %{"ok" => true} =
             cli_post(
               token,
               "/v1/cli/triage/chat",
               Map.merge(slack, %{"id" => "C_NEW", "enabled" => false})
             )
             |> json_response(200)

    assert_received {:group_triage, :set_chat,
                     %{connect_id: "con_slack_1", chat_id: "C_NEW", enabled: false}}

    # Its timeline is the group triage one, with a group cursor and kinds.
    assert %{"data" => %{"items" => [%{"id" => "sgb_slack_1", "kind" => "delegate"}]}} =
             cli_get(token, "/v1/cli/triage/timeline", Map.put(slack, "kind", "delegate"))
             |> json_response(200)

    assert %{"error" => %{"code" => "invalid_cursor"}} =
             cli_get(token, "/v1/cli/triage/timeline", Map.put(slack, "cursor", "not-a-cursor"))
             |> json_response(400)

    merged = cli_get(token, "/v1/cli/triage/timeline", scope) |> json_response(200)

    assert merged["data"]["items"]
           |> Enum.filter(&(&1["provider"] == "slack"))
           |> Enum.map(& &1["id"]) ==
             ["sgb_slack_1"]

    # The older Slack engine is neither read for writes nor changed.
    refute_received {:slack_triage, _, _}
    refute_received {:slack_triage, _, _, _}
    refute_received {:slack_triage, _, _, _, _}
  end

  test "when group overview is unavailable, the older Slack engine is never read in its place",
       %{org: org, support: support, token: token} do
    update_script(%{group_overview_error: {:error, :unavailable}})
    scope = %{"org" => org.slug, "project" => support.slug}

    for {filter, expected_unavail} <- [{%{}, "group_chat"}, {%{"provider" => "slack"}, "slack"}] do
      status =
        cli_get(token, "/v1/cli/triage/status", Map.merge(scope, filter)) |> json_response(200)

      assert expected_unavail in status["data"]["unavailable"]
      refute Enum.any?(status["data"]["swarms"], &(&1["state"] == "ready"))

      refute Enum.any?(
               status["data"]["swarms"],
               &Enum.any?(&1["sources"], fn s -> s["provider"] == "slack" end)
             )
    end

    refute_received {:slack_triage, :posture, _}
  end

  test "an org on Slack group triage reports its status without the older engine, even when that is down",
       %{org: org, support: support, token: token} do
    update_script(%{slack_group: true, slack_posture_error: true})

    for filter <- [%{}, %{"provider" => "slack"}] do
      status =
        cli_get(token, "/v1/cli/triage/status", Map.merge(%{"org" => org.slug}, filter))
        |> json_response(200)

      assert status["data"]["unavailable"] == []
      support_id = support.id

      assert [%{"project_id" => ^support_id, "state" => "ready"} = swarm] =
               Enum.filter(status["data"]["swarms"], &(&1["project_id"] == support.id))

      assert [%{"connect_id" => "con_slack_1"}] =
               Enum.filter(swarm["sources"], &(&1["provider"] == "slack"))
    end

    refute_received {:slack_triage, :posture, _}
  end

  test "rejects explicit --connect belonging to another provider on the same swarm", %{
    org: org,
    support: support,
    token: token
  } do
    # con_tg_1 is a Telegram connect on Support; requesting it as Lark must 404 without mutating.
    body =
      cli_post(token, "/v1/cli/triage/source", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "lark",
        "connect_id" => "con_tg_1",
        "enabled" => false
      })
      |> json_response(404)

    assert body["error"]["code"] == "source_not_found"
    refute_received {:group_triage, :set_source, _}
  end

  test "single-project status scopes group overview to that project and reports partial/unavailable states",
       %{org: org, support: support, other: other, token: token} do
    # Healthy single-project status only queries Support's group, not Finance's.
    ok_body =
      cli_get(token, "/v1/cli/triage/status", %{"org" => org.slug, "project" => support.slug})
      |> json_response(200)

    assert [%{"project_id" => support_id, "state" => "ready"}] = ok_body["data"]["swarms"]
    assert support_id == support.id
    assert ok_body["data"]["unavailable"] == []

    support_group = support.salix_group_id
    other_group = other.salix_group_id
    assert_received {:group_triage, :overview, %{group_id: ^support_group}}
    refute_received {:group_triage, :overview, %{group_id: ^other_group}}

    # When group triage overview fails, nothing says which engine serves
    # Slack: neither is shown, Slack and group chat are unavailable, and
    # connect resolution returns 503 runtime_unavailable instead of 404.
    update_script(%{group_overview_error: {:error, :unavailable}})

    degraded =
      cli_get(token, "/v1/cli/triage/status", %{"org" => org.slug, "project" => support.slug})
      |> json_response(200)

    assert [%{"state" => "unavailable", "sources" => []}] = degraded["data"]["swarms"]
    assert degraded["data"]["unavailable"] == ["group_chat"]

    tg_only_degraded =
      cli_get(token, "/v1/cli/triage/status", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram"
      })
      |> json_response(200)

    assert [%{"state" => "unavailable"}] = tg_only_degraded["data"]["swarms"]
    assert tg_only_degraded["data"]["unavailable"] == ["group_chat"]

    enable_err =
      cli_post(token, "/v1/cli/triage/source", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram",
        "enabled" => true
      })
      |> json_response(503)

    assert enable_err["error"]["code"] == "runtime_unavailable"
  end

  test "add_chats reports actual added and rejected ids when Salix rejects some chats", %{
    org: org,
    support: support,
    token: token
  } do
    update_script(%{reject_chat_ids: ["-100bad"]})

    body =
      cli_post(token, "/v1/cli/triage/chats/add", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram",
        "places" => [%{"id" => "-100888"}, %{"id" => "-100bad"}]
      })
      |> json_response(200)

    assert body["data"]["added"] == ["-100888"]
    assert body["data"]["rejected"] == ["-100bad"]
  end

  test "timeline enforces strict kind/place filtering, rejects cursor without provider, and surfaces truncation",
       %{org: org, support: support, token: token} do
    # 1. Invalid kind -> 400.
    bad_kind =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "project" => support.slug,
        "kind" => "bogus"
      })
      |> json_response(400)

    assert bad_kind["error"]["code"] == "invalid_kind"

    # 2. Cursor without --provider -> 400.
    bad_cursor =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "project" => support.slug,
        "cursor" => "opaque_cursor"
      })
      |> json_response(400)

    assert bad_cursor["error"]["code"] == "cursor_requires_provider"

    # 3. --kind delegate returns only delegate items (Slack's delegate batch).
    delegate_only =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "project" => support.slug,
        "kind" => "delegate"
      })
      |> json_response(200)

    assert [%{"id" => "sgb_slack_1", "provider" => "slack", "kind" => "delegate"}] =
             delegate_only["data"]["items"]

    # 4. --place -100999 without --provider skips Slack (not a Slack channel) and returns only Telegram.
    place_filtered =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "project" => support.slug,
        "place" => "-100999"
      })
      |> json_response(200)

    assert [%{"provider" => "telegram", "place" => %{"id" => "-100999"}}] =
             place_filtered["data"]["items"]

    # 5. Single group provider forwards provider into Salix activity query.
    tg_only =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram"
      })
      |> json_response(200)

    assert [%{"provider" => "telegram"}] = tg_only["data"]["items"]
    assert_received {:group_triage, :activity, %{provider: "telegram"}}

    # 6. Merged timeline reports truncated=true when an underlying source has next_cursor.
    update_script(%{group_activity_next_cursor: {1_700_000_000_000_000, "ltb_tg_1"}})

    merged =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "project" => support.slug
      })
      |> json_response(200)

    assert merged["data"]["unavailable"] == []
    assert merged["data"]["truncated"] == true
    assert merged["data"]["next_cursor"] == nil

    # 7. Malformed or out-of-range group cursor returns 400 invalid_cursor instead of resetting or crashing.
    for bad <- ["corrupted_cursor", "99999999999999999999999999:ltb_1"] do
      bad_group_cursor =
        cli_get(token, "/v1/cli/triage/timeline", %{
          "org" => org.slug,
          "project" => support.slug,
          "provider" => "telegram",
          "cursor" => bad
        })
        |> json_response(400)

      assert bad_group_cursor["error"]["code"] == "invalid_cursor"
    end
  end

  test "partial add_chats errors return per-id added, rejected, and unconfirmed for both Slack and group providers",
       %{org: org, support: support, token: token} do
    # Slack partial add with conflict + failure returns per-id added & rejected lists on 409.
    update_script(%{conflict_chat_ids: ["C_CLAIMED"], reject_chat_ids: ["C_BAD"]})

    slack_partial =
      cli_post(token, "/v1/cli/triage/chats/add", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "slack",
        "places" => [%{"id" => "C_OK"}, %{"id" => "C_CLAIMED"}, %{"id" => "C_BAD"}]
      })
      |> json_response(409)

    assert slack_partial["error"]["code"] == "chat_already_claimed"
    assert slack_partial["error"]["details"]["added"] == ["C_OK"]
    assert slack_partial["error"]["details"]["rejected"] == ["C_CLAIMED", "C_BAD"]
    assert slack_partial["error"]["details"]["unconfirmed"] == []

    # Group partial add with conflict + failure returns per-id added & rejected lists on 409.
    update_script(%{conflict_chat_ids: ["-100claimed"], reject_chat_ids: ["-100bad"]})

    group_partial =
      cli_post(token, "/v1/cli/triage/chats/add", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram",
        "places" => [%{"id" => "-100888"}, %{"id" => "-100claimed"}, %{"id" => "-100bad"}]
      })
      |> json_response(409)

    assert group_partial["error"]["code"] == "chat_already_claimed"
    assert group_partial["error"]["details"]["added"] == ["-100888"]
    assert group_partial["error"]["details"]["rejected"] == ["-100claimed", "-100bad"]
    assert group_partial["error"]["details"]["unconfirmed"] == []

    # Group add_chats RPC timeout / unavailability reports every ID as unconfirmed, never rejected.
    update_script(%{group_add_error: {:error, :unavailable}})

    group_timeout =
      cli_post(token, "/v1/cli/triage/chats/add", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram",
        "places" => [%{"id" => "-1001"}, %{"id" => "-1002"}]
      })
      |> json_response(503)

    assert group_timeout["error"]["code"] == "runtime_unavailable"
    assert group_timeout["error"]["details"]["added"] == []
    assert group_timeout["error"]["details"]["rejected"] == []
    assert group_timeout["error"]["details"]["unconfirmed"] == ["-1001", "-1002"]

    # Router handoff during set_source returns 409 router_changed instead of confirming stale Router.
    update_script(%{group_router_changed: true})

    handoff =
      cli_post(token, "/v1/cli/triage/source", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "telegram",
        "enabled" => true
      })
      |> json_response(409)

    assert handoff["error"]["code"] == "router_changed"
  end

  test "archived project router cannot be targeted by bare --agent id", %{
    org: org,
    other: other,
    token: token
  } do
    [finance_router] = Agents.list_agents(other.id) |> Enum.filter(&(&1.role == "router"))

    BridgeForTeams.Repo.update!(Ecto.Changeset.change(other, archived_at: SystemsClock.utc_now()))

    body =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "agent" => finance_router.id,
        "provider" => "telegram"
      })
      |> json_response(404)

    assert body["error"]["code"] == "agent_not_found"
  end

  test "single-project and single-agent requests do not fail when an unrelated project exceeds the 500-agent roster cap",
       %{org: org, support: support, other: other, support_router: support_router, token: token} do
    # Poison Finance's roster so any org-wide Triage.router_agents(org) call would crash.
    update_script(%{poison_group_id: other.salix_group_id})

    assert {:error, :agent_roster_requires_pagination} =
             BridgeForTeams.Agents.fetch_agents(other.id)

    # 1. Single-project status succeeds without reading Finance.
    status_body =
      cli_get(token, "/v1/cli/triage/status", %{"org" => org.slug, "project" => support.slug})
      |> json_response(200)

    assert [%{"project_id" => support_id, "state" => "ready"}] = status_body["data"]["swarms"]
    assert support_id == support.id

    # 2. Single-agent timeline succeeds without reading Finance.
    timeline_body =
      cli_get(token, "/v1/cli/triage/timeline", %{
        "org" => org.slug,
        "agent" => support_router.id,
        "provider" => "telegram"
      })
      |> json_response(200)

    assert [%{"provider" => "telegram"}] = timeline_body["data"]["items"]

    # 3. Single-project source mutation succeeds without reading Finance.
    enable_body =
      cli_post(token, "/v1/cli/triage/source", %{
        "org" => org.slug,
        "project" => support.slug,
        "provider" => "slack",
        "enabled" => true
      })
      |> json_response(200)

    assert enable_body["data"]["enabled"] == true
  end

  defp update_script(changes) do
    current = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :cli_triage_test_script)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :cli_triage_test_script,
      Map.merge(current, changes)
    )
  end

  defp cli_get(token, path, params) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> get(path, params)
  end

  defp cli_post(token, path, body) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end
end
