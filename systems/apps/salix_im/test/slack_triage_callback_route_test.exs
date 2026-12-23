defmodule SalixIM.SlackTriageCallbackRouteTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixIM.Provider.Slack.ThreadRouteOwner
  alias SalixIM.TestSupport.BanditServer
  alias SalixIM.{ProviderHTTP, SlackMessageMirror}
  alias SalixStore.{CasRecord, Ids, Keys, Repo, S3, ULID}

  defmodule TestAgentDelivery do
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent_id, payload, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :triage_route_test_pid),
        {:explicit_mention_delivery, agent_id, payload, opts}
      )

      {:ok, :created}
    end

    @impl true
    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_supported}

    @impl true
    def get_session_messages(_agent_id, _session_id), do: {:error, :not_supported}
  end

  defmodule TestMirror do
    @behaviour SlackMessageMirror

    @impl true
    def record_batch(_rows), do: :ok

    @impl true
    def record_reaction_batch(_rows), do: :ok

    @impl true
    def record_pin_batch(_rows), do: :ok

    @impl true
    def record_metadata_batch(_rows), do: :ok

    @impl true
    def record_event_triggers(_rows), do: :ok
  end

  defmodule TestSlack do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      body =
        case conn.request_path do
          "/api/conversations.info" ->
            %{
              "ok" => true,
              "channel" => %{
                "id" => "C_TRIAGE_CALLBACK",
                "is_member" => true,
                "is_ext_shared" => false
              }
            }

          "/api/conversations.members" ->
            %{
              "ok" => true,
              "members" => ["U_TRIAGE_HUMAN", "U_TRIAGE_BOT"],
              "response_metadata" => %{"next_cursor" => ""}
            }

          "/api/conversations.replies" ->
            %{"ok" => true, "messages" => [], "has_more" => false}

          "/api/conversations.history" ->
            %{"ok" => true, "messages" => [], "has_more" => false}

          "/api/users.info" ->
            {:ok, raw, _conn} = read_body(conn)
            user_id = URI.decode_query(raw)["user"] || "U_TRIAGE_HUMAN"

            %{
              "ok" => true,
              "user" => %{
                "id" => user_id,
                "team_id" => "T_TRIAGE_CALLBACK",
                "is_restricted" => false,
                "is_ultra_restricted" => false,
                "is_stranger" => false,
                "profile" => %{"display_name" => "Test participant"}
              }
            }

          # A handoff reply that names only a bot ID resolves it here.
          "/api/bots.info" ->
            {:ok, raw, _conn} = read_body(conn)
            bot_id = URI.decode_query(raw)["bot"]

            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:salix_im, :triage_route_test_pid),
              {:bots_info, bot_id}
            )

            case SystemsRuntime.get_env(:salix_im, :triage_route_bots_info_down) do
              true ->
                :server_error

              error when is_binary(error) ->
                %{"ok" => false, "error" => error}

              _ ->
                case bot_id do
                  "B_HANDOFF_APP" ->
                    %{"ok" => true, "bot" => %{"user_id" => "U_HANDOFF_APP"}}

                  "B_OTHER_BOT" ->
                    %{"ok" => true, "bot" => %{"user_id" => "U_RELAY_BOT"}}

                  _ ->
                    %{"ok" => false, "error" => "bot_not_found"}
                end
            end

          # Ingress marks every delivered @-mention with :eyes:; an answered
          # question card swaps :bell: for :white_check_mark:.
          path when path in ["/api/reactions.add", "/api/reactions.remove"] ->
            %{"ok" => true}

          path when path in ["/api/chat.update", "/api/chat.postEphemeral"] ->
            {:ok, raw, _conn} = read_body(conn)

            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:salix_im, :triage_route_test_pid),
              {:slack_write, path, URI.decode_query(raw)}
            )

            %{"ok" => true}

          _ ->
            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:salix_im, :triage_route_test_pid),
              {:unexpected_slack_request, conn.request_path}
            )

            %{"ok" => false, "error" => "unexpected_test_request"}
        end

      status = if body == :server_error, do: 503, else: 200
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end
  end

  defmodule TestOutbox do
    def append(row, kind \\ "message", _context \\ %{}) do
      event = if kind == "reaction", do: :reaction_mirrored, else: :mirrored

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :triage_route_test_pid),
        {event, row}
      )

      :ok
    end
  end

  setup do
    previous = %{
      s3_backend: SystemsRuntime.get_env(:salix_store, :s3_backend),
      delivery: SystemsRuntime.get_env(:salix_im, :agent_delivery_mod),
      mirror: SystemsRuntime.get_env(:salix_im, :slack_message_mirror_mod),
      outbox: SystemsRuntime.get_env(:salix_im, :slack_message_mirror_outbox),
      slack_api: SystemsRuntime.get_env(:salix_im, :slack_api_base_url),
      test_pid: SystemsRuntime.get_env(:salix_im, :triage_route_test_pid)
    }

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, TestAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, TestMirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_outbox, TestOutbox)
    SystemsRuntime.put_env(:salix_im, :triage_route_test_pid, SystemsRuntime.Proc.self())
    slack_base = BanditServer.serve_shared_plug!(TestSlack)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "#{slack_base}/api")
    use_legacy_channel_authority!()

    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    agent_id = Ids.new_agent_id(group_id)
    connect_id = Ids.new_connect_id()

    group = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "router_agent_id" => agent_id,
      "router_conversation_id" => Ids.new_conversation_id()
    }

    agent = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "agent_id" => agent_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id(),
      "heartbeat_schedule_id" => Ids.new_schedule_id()
    }

    connect = %{
      "provider" => "slack",
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "connect_generation" => ULID.generate(),
      "workspace_id" => "T_TRIAGE_CALLBACK",
      "approved_channel_id" => "C_TRIAGE_CALLBACK",
      "inbound_agent_id" => agent_id,
      "app_id" => "A_TRIAGE_CALLBACK",
      "bot_user_id" => "U_TRIAGE_BOT",
      "bot_id" => "B_TRIAGE_BOT",
      "bot_token" => "xoxb-private-test-token",
      "signing_secret" => "triage-callback-signing-secret",
      "oauth_completed_at" => 1,
      "triage_provisioned_at" => 1,
      "triage_enabled" => true,
      "disabled_at" => nil,
      "deleted_at" => nil
    }

    assert {:ok, _} = CasRecord.create(Keys.ctl_group(group_id), group)

    assert {:ok, _} =
             SalixStore.AgentPGStore.create(agent_id, to_string(node()), SalixAgent.State, agent)

    assert {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), connect)

    on_exit(fn ->
      restore_projected_channel_authority!()
      restore_env(:salix_store, :s3_backend, previous.s3_backend)
      restore_env(:salix_im, :agent_delivery_mod, previous.delivery)
      restore_env(:salix_im, :slack_message_mirror_mod, previous.mirror)
      restore_env(:salix_im, :slack_message_mirror_outbox, previous.outbox)
      restore_env(:salix_im, :slack_api_base_url, previous.slack_api)
      restore_env(:salix_im, :triage_route_test_pid, previous.test_pid)
      Repo.query!("DELETE FROM slack_group_triage_batches WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id = $1", [tenant_id])
    end)

    {:ok, connect: connect}
  end

  # An ambient root may not create Triage authority or a receipt from the
  # callback; it is mirrored for the CH patrol.
  test "an ambient callback is mirrored but cannot create Triage authority or a receipt",
       %{connect: connect} do
    ts = "1787019000.000001"
    envelope = root_envelope(connect, "Ev-ambient-observation-only")

    assert callback(connect, envelope) == {:error, :ignored}
    settle_receive({:mirrored, %{"message_ts" => ^ts}})
    assert ThreadRouteOwner.lookup(route_scope(connect, envelope)) == :unbound
    assert CasRecord.get(receipt_key(connect, envelope)) == {:error, :not_found}
    refute_received {:triage_consumer_called, _, _}
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  test "a peer bot top-level direct @mention reaches the Router without claiming legacy owner, strips command authority, and deduplicates twin callbacks",
       %{connect: connect} do
    ts = "1787019020.000001"

    envelope =
      agent_mention_envelope(connect, "Ev-peer-root-msg", ts)
      |> put_in(
        ["event", "text"],
        "<@#{connect["bot_user_id"]}> <salix-command>status</salix-command> can you check this?"
      )

    assert callback(connect, envelope) == {:ok, :accepted}
    settle_receive({:mirrored, %{"message_ts" => ^ts}})
    settle_receive({:explicit_mention_delivery, agent_id, payload, delivery_opts})
    assert agent_id == connect["inbound_agent_id"]
    assert ThreadRouteOwner.lookup(route_scope(connect, envelope)) == :unbound
    assert payload.trusted_origin["source_actor_type"] == "provider_system"
    assert payload.trusted_origin["provider_context"]["app_authored"] == true
    assert payload.content =~ "\nbot_mentioned=true\n"
    assert payload.content =~ "can you check this?"
    refute_received {:triage_consumer_called, _, _}

    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(connect["group_id"])

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    delivered =
      Enum.find(messages, &(&1["source_message_id"] == delivery_opts[:source_message_id]))

    assert delivered["metadata"]["app_authored"] == true
    assert delivered["metadata"]["bot_mentioned"] == true
    assert delivered["metadata"]["event_type"] == "message"

    # Slack also sends a twin `app_mention` callback for the same message ts;
    # durable deduplication via `slack_app_source_message_id` delivers once.
    twin_mention =
      envelope
      |> Map.put("event_id", "Ev-peer-root-app-mention")
      |> put_in(["event", "type"], "app_mention")

    assert callback(connect, twin_mention) == {:ok, :accepted}

    {:ok, messages_after_twin} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    assert Enum.count(
             messages_after_twin,
             &(&1["source_message_id"] == delivery_opts[:source_message_id])
           ) == 1

    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 100)
  end

  test "a bot_profile-only peer @mention stays app_authored, does not execute <salix-command>, and deduplicates twin callbacks",
       %{connect: connect} do
    ts = "1787019020.500001"

    envelope = %{
      "team_id" => connect["workspace_id"],
      "event_id" => "Ev-peer-profile-only-msg",
      "event" => %{
        "type" => "message",
        "channel" => "C_TRIAGE_CALLBACK",
        "channel_type" => "channel",
        "user" => "U_PEER_PROFILE_ONLY",
        "bot_profile" => %{
          "id" => "B_PROFILE_ONLY",
          "app_id" => "A_PROFILE_ONLY",
          "name" => "Peer Relay"
        },
        "text" =>
          "<@#{connect["bot_user_id"]}> <salix-command>status</salix-command> check profile-only bot",
        "ts" => ts,
        "event_ts" => ts
      }
    }

    assert callback(connect, envelope) == {:ok, :accepted}
    settle_receive({:mirrored, %{"message_ts" => ^ts}})
    settle_receive({:explicit_mention_delivery, agent_id, payload, delivery_opts})
    assert agent_id == connect["inbound_agent_id"]
    assert ThreadRouteOwner.lookup(route_scope(connect, envelope)) == :unbound
    assert payload.trusted_origin["source_actor_type"] == "provider_system"
    assert payload.trusted_origin["provider_context"]["app_authored"] == true
    assert payload.content =~ "\nbot_mentioned=true\n"
    assert payload.content =~ "\napp_authored=true\n"
    assert payload.content =~ "<salix-command>status</salix-command> check profile-only bot"

    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(connect["group_id"])

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    delivered =
      Enum.find(messages, &(&1["source_message_id"] == delivery_opts[:source_message_id]))

    assert delivered["metadata"]["app_authored"] == true
    assert delivered["metadata"]["source_app_id"] == "A_PROFILE_ONLY"
    assert delivered["metadata"]["source_bot_id"] == "B_PROFILE_ONLY"
    assert delivered["metadata"]["event_type"] == "message"

    assert delivery_opts[:source_message_id] ==
             "im_provider:slack:#{connect["connect_id"]}:C_TRIAGE_CALLBACK:#{ts}"

    twin_mention =
      envelope
      |> Map.put("event_id", "Ev-peer-profile-only-app-mention")
      |> put_in(["event", "type"], "app_mention")

    assert callback(connect, twin_mention) == {:ok, :accepted}

    {:ok, messages_after_twin} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    assert Enum.count(
             messages_after_twin,
             &(&1["source_message_id"] == delivery_opts[:source_message_id])
           ) == 1

    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 100)
  end

  test "a peer bot direct @mention in an unjoined thread reaches the Router while preserving owner, respecting :left/:yielded, and failing closed on store errors",
       %{connect: connect} do
    # 1. Unjoined thread with :unbound owner reaches the Router without claiming :legacy.
    unbound_root_ts = "1787019021.000001"
    unbound_reply_ts = "1787019021.000002"

    unjoined_reply =
      bot_reply_envelope(connect, "Ev-peer-unjoined-msg", unbound_reply_ts, unbound_root_ts)
      |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> can you verify this deploy?")

    assert callback(connect, unjoined_reply) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, agent_id, payload, delivery_opts})
    assert agent_id == connect["inbound_agent_id"]
    assert ThreadRouteOwner.lookup(route_scope(connect, unjoined_reply)) == :unbound
    assert payload.trusted_origin["source_actor_type"] == "provider_system"
    assert payload.trusted_origin["provider_context"]["app_authored"] == true
    assert payload.content =~ "\nbot_mentioned=true\n"

    twin_unjoined =
      unjoined_reply
      |> Map.put("event_id", "Ev-peer-unjoined-app-mention")
      |> put_in(["event", "type"], "app_mention")

    assert callback(connect, twin_unjoined) == {:ok, :accepted}
    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(connect["group_id"])

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    assert Enum.count(messages, &(&1["source_message_id"] == delivery_opts[:source_message_id])) ==
             1

    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 100)

    # 2. Unjoined thread owned by :triage reaches the Router and preserves :triage owner.
    {triage_root, triage_scope, triage_identity} = projected_triage_thread!(connect)

    triage_peer_mention =
      bot_reply_envelope(
        connect,
        "Ev-peer-triage-thread-mention",
        "1787019022.000002",
        triage_root["event"]["ts"]
      )
      |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> check this triage thread")

    assert callback(connect, triage_peer_mention) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, triage_payload, _})
    assert triage_payload.content =~ "\nbot_mentioned=true\n"
    assert ThreadRouteOwner.verify_claim(triage_scope, :triage, triage_identity) == {:ok, :triage}

    # 3. :left thread ignores peer-bot direct @mention (both message and app_mention).
    left_root_ts = "1787019023.000001"

    left_identity = [
      connect["group_id"],
      connect["connect_id"],
      connect["workspace_id"],
      connect["bot_user_id"],
      connect["approved_channel_id"],
      left_root_ts
    ]

    assert :ok = apply(SalixStore.SlackRouterThreadParticipations, :mark_left, left_identity)

    for {event_id, type, ts} <- [
          {"Ev-peer-left-msg", "message", "1787019023.000002"},
          {"Ev-peer-left-mention", "app_mention", "1787019023.000003"}
        ] do
      left_peer =
        bot_reply_envelope(connect, event_id, ts, left_root_ts)
        |> put_in(["event", "type"], type)
        |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> please rejoin")

      assert callback(connect, left_peer) == {:error, :ignored}
    end

    assert apply(SalixStore.SlackRouterThreadParticipations, :status, left_identity) == :left
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)

    # 4. :yielded thread admits peer-bot direct @mention without restoring :yielded.
    yielded_root_ts = "1787019024.000001"

    yielded_identity = [
      connect["group_id"],
      connect["connect_id"],
      connect["workspace_id"],
      connect["bot_user_id"],
      connect["approved_channel_id"],
      yielded_root_ts
    ]

    assert :ok =
             apply(
               SalixStore.SlackRouterThreadParticipations,
               :mark_participating,
               yielded_identity
             )

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.record_pending_handoff(
               yielded_identity,
               "U_HANDOFF_APP",
               1_787_019_024_000_002
             )

    assert {:ok, :yielded} =
             SalixStore.SlackRouterThreadParticipations.confirm_yield(
               yielded_identity,
               "U_HANDOFF_APP",
               1_787_019_024_000_003
             )

    yielded_peer_mention =
      bot_reply_envelope(connect, "Ev-peer-yielded-mention", "1787019024.000004", yielded_root_ts)
      |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> confirm status")

    assert callback(connect, yielded_peer_mention) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, yielded_payload, _})
    assert yielded_payload.content =~ "\nbot_mentioned=true\n"
    assert participation(yielded_identity, :status) == :yielded

    # 5. Store failure on participation lookup fails closed (:slack_route_unavailable).
    locked_top = agent_mention_envelope(connect, "Ev-peer-locked-top", "1787019025.000001")

    locked_reply =
      bot_reply_envelope(
        connect,
        "Ev-peer-locked-reply",
        "1787019025.000002",
        "1787019025.000000"
      )
      |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> locked check")

    locked_results =
      while_participations_locked(fn ->
        [callback(connect, locked_top), callback(connect, locked_reply)]
      end)

    assert locked_results == [
             {:error, :slack_route_unavailable},
             {:error, :slack_route_unavailable}
           ]

    refute_received {:explicit_mention_delivery, _, _, _}

    # 6. Store failure on ThreadRouteOwner.lookup fails closed (:slack_route_unavailable).
    bad_gen_connect = update_connect!(connect, %{"connect_generation" => ""})

    bad_gen_top =
      agent_mention_envelope(bad_gen_connect, "Ev-peer-bad-gen-top", "1787019026.000001")

    bad_gen_reply =
      bot_reply_envelope(
        bad_gen_connect,
        "Ev-peer-bad-gen-reply",
        "1787019026.000002",
        "1787019026.000000"
      )
      |> put_in(["event", "text"], "<@#{bad_gen_connect["bot_user_id"]}> bad gen check")

    assert callback(bad_gen_connect, bad_gen_top) == {:error, :slack_route_unavailable}
    assert callback(bad_gen_connect, bad_gen_reply) == {:error, :slack_route_unavailable}
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  test "own bot echoes, peer bot DMs, and unmentioned peer bot roots or unjoined replies remain ignored",
       %{connect: connect} do
    # 1. Own bot echo mentioning self is ignored.
    own_mention =
      agent_mention_envelope(connect, "Ev-own-bot-mention", "1787019027.000001")
      |> put_in(["event", "user"], connect["bot_user_id"])
      |> put_in(["event", "bot_id"], connect["bot_id"])
      |> put_in(["event", "app_id"], connect["app_id"])

    assert callback(connect, own_mention) == {:error, :ignored}

    # 2. Same-app other bot mentioning self is ignored (from_own_triage_connect?).
    same_app_mention =
      agent_mention_envelope(connect, "Ev-same-app-mention", "1787019027.000002")
      |> put_in(["event", "app_id"], connect["app_id"])

    assert callback(connect, same_app_mention) == {:error, :ignored}

    # 3. Peer bot DM mentioning self is ignored.
    peer_dm =
      agent_mention_envelope(connect, "Ev-peer-dm-mention", "1787019027.000003")
      |> put_in(["event", "channel"], "D_PEER_DM")
      |> put_in(["event", "channel_type"], "im")

    assert callback(connect, peer_dm) == {:error, :ignored}

    # 4. Unmentioned peer bot top-level message is ignored (not delivered directly).
    unmentioned_top =
      agent_mention_envelope(connect, "Ev-peer-top-no-mention", "1787019027.000004")
      |> put_in(["event", "text"], "routine deploy finished")

    assert callback(connect, unmentioned_top) == {:error, :ignored}

    # 5. Unmentioned peer bot reply in an unjoined thread is ignored.
    unmentioned_unjoined =
      bot_reply_envelope(
        connect,
        "Ev-peer-unjoined-no-mention",
        "1787019027.000006",
        "1787019027.000005"
      )

    assert callback(connect, unmentioned_unjoined) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
  end

  test "a human app mention remains an explicit command callback", %{connect: connect} do
    envelope = human_mention_envelope(connect, "Ev-human-command", "1787019010.000001")

    assert callback(connect, envelope) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, agent_id, payload, _opts})
    assert agent_id == connect["inbound_agent_id"]
    assert payload.content =~ "\nbot_mentioned=true\n"
    assert ThreadRouteOwner.lookup(route_scope(connect, envelope)) == {:ok, :legacy}
    refute_received {:triage_consumer_called, _, _}
  end

  defmodule MentionScope do
    def resolve_scope(_tenant_id, _group_id, _router_agent_id),
      do: {:ok, %{project_id: "slack-mention-project", agent_id: "agent-1"}}
  end

  test "a direct mention in a watched internal channel carries the project's unified knowledge",
       %{connect: connect} do
    previous = SystemsRuntime.get_env(:salix_im, :group_triage_scope)
    SystemsRuntime.put_env(:salix_im, :group_triage_scope, MentionScope)

    on_exit(fn ->
      restore_env(:salix_im, :group_triage_scope, previous)

      Repo.query!("DELETE FROM triage_context_entries WHERE project_id = 'slack-mention-project'")
    end)

    channel = connect["approved_channel_id"]
    t0 = [now: ~U[2026-02-02 00:00:00Z]]

    scope = %{
      tenant_id: connect["tenant_id"],
      provider: "slack",
      connect_id: connect["connect_id"],
      group_id: connect["group_id"]
    }

    project = %{knowledge_project_id: "slack-mention-project"}

    {:ok, _} =
      SalixStore.SlackGroupTriage.upsert_source(
        Map.merge(
          scope,
          Map.merge(project, %{router_agent_id: connect["inbound_agent_id"], enabled: true})
        ),
        t0
      )

    {:ok, _chat} =
      SalixStore.SlackGroupTriage.add_or_enable_chat(
        Map.merge(scope, Map.merge(project, %{chat_id: channel, chat_name: "triage"})),
        t0
      )

    ref = "slack://#{connect["workspace_id"]}/#{channel}/1787019001.000001"

    {:ok, %{"active_count" => 1}} =
      SalixStore.TriageProductRuntime.record_group_triage_context(
        "slack-mention-project",
        "agent-1",
        "batch-seed",
        [
          %{
            "kind" => "decision",
            "subject" => "rollout",
            "value" => "Ship to 10% on Friday",
            "confidence" => "explicit",
            "source_refs" => [ref],
            "source_attribution" => [
              %{
                "source_ref" => ref,
                "actor_id" => "slack:U_TRIAGE_HUMAN",
                "message_ts" => "2026-02-02T00:00:10.000Z",
                "ts_verified" => true
              }
            ]
          }
        ]
      )

    envelope =
      human_mention_envelope(connect, "Ev-mention-knowledge", "1787019090.000001")
      |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> rollout")

    assert callback(connect, envelope) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, payload, _opts})

    assert [%{role: "user", content: content}] =
             payload
             |> Map.get(:pre_deliveries, [])
             |> List.wrap()
             |> Enum.filter(&String.ends_with?(&1.source_message_id, ":channel-knowledge"))

    assert content =~ "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON="
    assert content =~ "Ship to 10% on Friday"
    assert payload.trusted_origin["source_text"] == "<@#{connect["bot_user_id"]}> rollout"
  end

  test "a tenant on Slack group triage keeps its commands",
       %{connect: connect} do
    on_group_slack_triage!(connect)

    # A person's @mention is the Router's command, and their reply continues it.
    root = human_mention_envelope(connect, "Ev-gt-command", "1787019040.000001")
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, agent_id, _payload, _opts})
    assert agent_id == connect["inbound_agent_id"]

    reply =
      root_envelope(connect, "Ev-gt-command-reply")
      |> put_in(["event", "ts"], "1787019041.000001")
      |> put_in(["event", "event_ts"], "1787019041.000001")
      |> put_in(["event", "thread_ts"], root["event"]["ts"])

    assert callback(connect, reply) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _payload, _opts})

    # An ambient root is group triage's alone, once however often Slack
    # delivers it; neither command message is.
    ambient =
      root_envelope(connect, "Ev-gt-ambient")
      |> put_in(["event", "ts"], "1787019050.000001")
      |> put_in(["event", "event_ts"], "1787019050.000001")

    assert callback(connect, ambient) == {:error, :ignored}
    assert callback(connect, ambient) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}

    assert Repo.query!("SELECT thread_key, message_ids FROM slack_group_triage_batches").rows ==
             [["", ["1787019050.000001"]]]
  end

  test "directed_elsewhere double callback (message + app_mention / retry) stores once with directed_elsewhere flag and never delivers directly",
       %{connect: connect} do
    on_group_slack_triage!(connect)
    ts = "1787019300.000001"

    msg_env =
      connect
      |> root_envelope("Ev-de-msg-1")
      |> put_in(["event", "ts"], ts)
      |> put_in(["event", "event_ts"], ts)
      |> put_in(["event", "text"], "<@U_ALICE> we decided to freeze deploys on Fridays")

    mention_env =
      msg_env
      |> Map.put("event_id", "Ev-de-mention-1")
      |> put_in(["event", "type"], "app_mention")

    retry_env = Map.put(msg_env, "event_id", "Ev-de-msg-retry")

    assert callback(connect, msg_env) == {:error, :ignored}
    assert callback(connect, mention_env) == {:error, :ignored}
    assert callback(connect, retry_env) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}

    assert [[["1787019300.000001"], [stored]]] =
             Repo.query!("SELECT message_ids, messages_json FROM slack_group_triage_batches").rows

    assert stored["message_id"] == ts
    assert stored["directed_elsewhere"] == true
    assert stored["text"] =~ "freeze deploys on Fridays"
  end

  test "directed_elsewhere skips task-bound, participating, left, legacy-owned, and unavailable-owner threads, while legacy connect without generation observes enabled channels only",
       %{connect: connect} do
    on_group_slack_triage!(connect)
    channel = connect["approved_channel_id"]

    # 1. Task-bound thread -> skipped
    task_root = "1787019400.000001"

    {:ok, _binding} =
      CasRecord.create(
        Keys.ctl_im_slack_thread_binding(
          connect["group_id"],
          connect["connect_id"],
          channel,
          task_root
        ),
        %{
          "version" => 3,
          "provider" => "slack",
          "binding_type" => "task",
          "binding_status" => "active",
          "group_id" => connect["group_id"],
          "connect_id" => connect["connect_id"],
          "channel_id" => channel,
          "thread_ts" => task_root,
          "conversation_id" => SalixStore.Ids.new_conversation_id()
        }
      )

    task_reply =
      connect
      |> root_envelope("Ev-de-task-bound")
      |> put_in(["event", "ts"], "1787019401.000001")
      |> put_in(["event", "event_ts"], "1787019401.000001")
      |> put_in(["event", "thread_ts"], task_root)
      |> put_in(["event", "text"], "<@U_ALICE> task thread note")

    assert callback(connect, task_reply) == {:error, :ignored}

    # 2. Router participating thread -> skipped
    part_root = "1787019410.000001"

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.mark_participating(
               connect["group_id"],
               connect["connect_id"],
               connect["workspace_id"],
               connect["bot_user_id"],
               channel,
               part_root
             )

    part_reply =
      connect
      |> root_envelope("Ev-de-participating")
      |> put_in(["event", "ts"], "1787019411.000001")
      |> put_in(["event", "event_ts"], "1787019411.000001")
      |> put_in(["event", "thread_ts"], part_root)
      |> put_in(["event", "text"], "<@U_ALICE> participating thread note")

    assert callback(connect, part_reply) == {:error, :ignored}

    # 3. Router left thread -> skipped
    left_root = "1787019420.000001"

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.mark_left(
               connect["group_id"],
               connect["connect_id"],
               connect["workspace_id"],
               connect["bot_user_id"],
               channel,
               left_root
             )

    left_reply =
      connect
      |> root_envelope("Ev-de-left")
      |> put_in(["event", "ts"], "1787019421.000001")
      |> put_in(["event", "event_ts"], "1787019421.000001")
      |> put_in(["event", "thread_ts"], left_root)
      |> put_in(["event", "text"], "<@U_ALICE> left thread note")

    assert callback(connect, left_reply) == {:error, :ignored}

    # 4. Legacy-owned command thread -> skipped
    cmd_root = human_mention_envelope(connect, "Ev-de-cmd-root", "1787019430.000001")
    assert callback(connect, cmd_root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    cmd_reply =
      connect
      |> root_envelope("Ev-de-cmd-reply")
      |> put_in(["event", "ts"], "1787019431.000001")
      |> put_in(["event", "event_ts"], "1787019431.000001")
      |> put_in(["event", "thread_ts"], "1787019430.000001")
      |> put_in(["event", "text"], "<@U_ALICE> command thread note")

    assert callback(connect, cmd_reply) == {:error, :ignored}

    # 5. Provisioned connect with missing connect_generation (owner lookup :unavailable) -> skipped
    bad_gen_connect = update_connect!(connect, %{"connect_generation" => ""})

    bad_gen_msg =
      bad_gen_connect
      |> root_envelope("Ev-de-bad-gen")
      |> put_in(["event", "ts"], "1787019440.000001")
      |> put_in(["event", "event_ts"], "1787019440.000001")
      |> put_in(["event", "text"], "<@U_ALICE> unreadable owner")

    assert callback(bad_gen_connect, bad_gen_msg) == {:error, :ignored}

    refute_received {:explicit_mention_delivery, _, _, _}
    assert Repo.query!("SELECT message_ids FROM slack_group_triage_batches").rows == []

    # 6. Legacy connect without connect_generation observes enabled channel, skips unwatched channel
    legacy_connect =
      update_connect!(connect, %{
        "triage_provisioned_at" => 0,
        "approved_channel_id" => "",
        "connect_generation" => ""
      })

    legacy_unwatched =
      legacy_connect
      |> root_envelope("Ev-de-legacy-unwatched")
      |> put_in(["event", "channel"], "C_NOT_WATCHED")
      |> put_in(["event", "ts"], "1787019450.000001")
      |> put_in(["event", "event_ts"], "1787019450.000001")
      |> put_in(["event", "text"], "<@U_ALICE> unwatched channel note")

    assert callback(legacy_connect, legacy_unwatched) == {:error, :ignored}
    assert Repo.query!("SELECT message_ids FROM slack_group_triage_batches").rows == []

    legacy_watched =
      legacy_connect
      |> root_envelope("Ev-de-legacy-watched")
      |> put_in(["event", "channel"], channel)
      |> put_in(["event", "ts"], "1787019451.000001")
      |> put_in(["event", "event_ts"], "1787019451.000001")
      |> put_in(["event", "text"], "<@U_ALICE> legacy watched note")

    assert callback(legacy_connect, legacy_watched) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}

    assert [[["1787019451.000001"], [%{"directed_elsewhere" => true}]]] =
             Repo.query!("SELECT message_ids, messages_json FROM slack_group_triage_batches").rows
  end

  test "directed_elsewhere allows unjoined thread ({:ok, :unknown}) and stays retryable when participation lookup times out on a participating thread",
       %{connect: connect} do
    on_group_slack_triage!(connect)
    channel = connect["approved_channel_id"]

    # 1. Unjoined thread reply ({:ok, :unknown}) is observed with directed_elsewhere: true.
    unjoined_reply =
      connect
      |> root_envelope("Ev-de-unjoined-thread")
      |> put_in(["event", "ts"], "1787019501.000001")
      |> put_in(["event", "event_ts"], "1787019501.000001")
      |> put_in(["event", "thread_ts"], "1787019500.000001")
      |> put_in(["event", "text"], "<@U_ALICE> unjoined thread decision")

    assert callback(connect, unjoined_reply) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}

    assert [[["1787019501.000001"], [%{"directed_elsewhere" => true}]]] =
             Repo.query!("SELECT message_ids, messages_json FROM slack_group_triage_batches").rows

    Repo.query!("DELETE FROM slack_group_triage_batches")

    # 2. A participating thread whose participation lookup times out stores
    # zero rows. The message may hand the thread over, so Slack must retry it.
    part_root = "1787019510.000001"

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.mark_participating(
               connect["group_id"],
               connect["connect_id"],
               connect["workspace_id"],
               connect["bot_user_id"],
               channel,
               part_root
             )

    part_reply =
      connect
      |> root_envelope("Ev-de-part-timeout")
      |> put_in(["event", "ts"], "1787019511.000001")
      |> put_in(["event", "event_ts"], "1787019511.000001")
      |> put_in(["event", "thread_ts"], part_root)
      |> put_in(["event", "text"], "<@U_ALICE> participating thread during timeout")

    parent = SystemsRuntime.Proc.self()

    locker =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("LOCK TABLE slack_router_thread_participations IN ACCESS EXCLUSIVE MODE")
          SystemsRuntime.Proc.send(parent, :callback_participation_locked)

          receive do
            :unlock_callback_participation -> :ok
          end
        end)
      end)

    receive do
      :callback_participation_locked -> :ok
    end

    callback_result =
      try do
        callback(connect, part_reply)
      after
        SystemsRuntime.Proc.send(locker.pid, :unlock_callback_participation)
        Task.await(locker, :infinity)
      end

    assert callback_result == {:error, :slack_route_unavailable}
    refute_received {:explicit_mention_delivery, _, _, _}
    assert Repo.query!("SELECT message_ids FROM slack_group_triage_batches").rows == []
  end

  for family <- [:provisioned, :legacy] do
    @family family
    test "#{family}: an alert with its text only in attachments goes to group triage", %{
      connect: connect
    } do
      on_group_slack_triage!(connect)

      if @family == :legacy,
        do: update_connect!(connect, %{"triage_provisioned_at" => 0, "approved_channel_id" => ""})

      alert =
        root_envelope(connect, "Ev-gt-alert-#{@family}")
        |> update_in(["event"], &Map.delete(&1, "user"))
        |> put_in(["event", "subtype"], "bot_message")
        |> put_in(["event", "app_id"], "A_PAGER")
        |> put_in(["event", "bot_id"], "B_PAGER")
        |> put_in(["event", "bot_profile"], %{"name" => "PagerDuty"})
        |> put_in(["event", "text"], "")
        |> put_in(["event", "attachments"], [
          %{"title" => "[Triggered] api 5xx > 5%", "text" => "Service: api-gateway"}
        ])
        |> put_in(["event", "ts"], "1787019060.000001")
        |> put_in(["event", "event_ts"], "1787019060.000001")

      assert {:error, :ignored} = callback(connect, alert)
      refute_received {:explicit_mention_delivery, _, _, _}

      assert Repo.query!("SELECT message_ids, messages_json FROM slack_group_triage_batches").rows ==
               [
                 [
                   ["1787019060.000001"],
                   [
                     %{
                       "message_id" => "1787019060.000001",
                       "sender_id" => "B_PAGER",
                       "sender_name" => "PagerDuty",
                       "sender_type" => "app",
                       "sent_at_ms" => 1_787_019_060_000,
                       "text" => "[Triggered] api 5xx > 5%\nService: api-gateway"
                     }
                   ]
                 ]
               ]
    end
  end

  test "a reply in a thread the older triage owned goes to group triage", %{connect: connect} do
    {root, _scope, _identity} = projected_triage_thread!(connect)
    on_group_slack_triage!(connect)

    reply =
      root_envelope(connect, "Ev-gt-owned-reply")
      |> put_in(["event", "ts"], "1787019001.000001")
      |> put_in(["event", "event_ts"], "1787019001.000001")
      |> put_in(["event", "thread_ts"], root["event"]["ts"])

    assert callback(connect, reply) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}

    assert Repo.query!("SELECT thread_key, message_ids FROM slack_group_triage_batches").rows ==
             [[root["event"]["ts"], ["1787019001.000001"]]]
  end

  test "a press on a question card is the presser's command, once per card", %{connect: connect} do
    press = fn user ->
      payload = %{
        "type" => "block_actions",
        "api_app_id" => connect["app_id"],
        "team" => %{"id" => connect["workspace_id"]},
        "user" => %{"id" => user},
        "channel" => %{"id" => connect["approved_channel_id"]},
        "message" => %{
          "ts" => "1787019050.000001",
          "text" => "Deploy now?",
          "blocks" => [
            %{"type" => "markdown", "text" => "Deploy now?"},
            %{"type" => "actions", "block_id" => "bft_question_actions", "elements" => []}
          ]
        },
        "actions" => [
          %{
            "action_id" => "bft_question_send",
            "value" => Jason.encode!(%{"l" => ["Yes", "No"], "k" => "en"}),
            "action_ts" => "1787019051.000001"
          }
        ],
        "state" => %{
          "values" => %{
            "bft_question_actions" => %{
              "bft_question_pick" => %{"selected_option" => %{"value" => "0"}}
            }
          }
        }
      }

      raw = "payload=" <> URI.encode_www_form(Jason.encode!(payload))
      timestamp = SystemsClock.system_time(:second)

      mac =
        :crypto.mac(:hmac, :sha256, connect["signing_secret"], "v0:#{timestamp}:#{raw}")
        |> Base.encode16(case: :lower)

      headers = [
        {"x-slack-request-timestamp", Integer.to_string(timestamp)},
        {"x-slack-signature", "v0=" <> mac}
      ]

      ProviderHTTP.handle_slack_interaction(connect["app_id"], payload, headers, raw)
    end

    assert press.("U_TRIAGE_HUMAN") == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, agent_id, payload, _opts})
    assert agent_id == connect["inbound_agent_id"]
    assert inspect(payload, printable_limit: :infinity, limit: :infinity) =~ "Yes"
    settle_receive({:slack_write, "/api/chat.update", %{"ts" => "1787019050.000001"}})

    assert press.("U_OTHER_HUMAN") == {:ok, :accepted}
    settle_receive({:slack_write, "/api/chat.postEphemeral", %{"user" => "U_OTHER_HUMAN"}})
    refute_received {:explicit_mention_delivery, _, _, _}
    refute_received {:unexpected_slack_request, _}
  end

  test "another app's reply in a command thread reaches the Router", %{connect: connect} do
    root = human_mention_envelope(connect, "Ev-peer-agent-root", "1787019040.000001")
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    # The shape a Slack app posts under its own name or icon: no `user`, the
    # `bot_message` subtype, and its identity only in `bot_id`/`app_id`.
    reply =
      bot_reply_envelope(connect, "Ev-peer-agent-reply", "1787019041.000001", root["event"]["ts"])

    assert callback(connect, reply) == {:ok, :accepted}
    settle_receive({:mirrored, %{"message_ts" => "1787019041.000001"}})
    settle_receive({:explicit_mention_delivery, agent_id, _payload, _opts})
    assert agent_id == connect["inbound_agent_id"]
    assert ThreadRouteOwner.lookup(route_scope(connect, root)) == {:ok, :legacy}
    refute_received {:triage_consumer_called, _, _}
  end

  test "human file replies continue an owned thread and respect leave and unjoined checks", %{
    connect: connect
  } do
    root = human_mention_envelope(connect, "Ev-human-file-root", "1787019032.000001")
    root_ts = root["event"]["ts"]
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    image_only =
      root_envelope(connect, "Ev-human-file-only")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "")
      |> put_in(["event", "files"], [%{"id" => "F_HUMAN_1", "name" => "shot-1.png"}])
      |> put_in(["event", "ts"], "1787019033.000001")
      |> put_in(["event", "event_ts"], "1787019033.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, image_only) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, image_only_payload, _})

    assert inspect(image_only_payload, printable_limit: :infinity, limit: :infinity) =~
             "shot-1.png"

    text_and_image =
      root_envelope(connect, "Ev-human-file-with-text")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "没看到卡片")
      |> put_in(["event", "files"], [%{"id" => "F_HUMAN_2", "name" => "shot-2.png"}])
      |> put_in(["event", "ts"], "1787019034.000001")
      |> put_in(["event", "event_ts"], "1787019034.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, text_and_image) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, text_and_image_payload, _})
    assert text_and_image_payload.content =~ "没看到卡片"

    assert inspect(text_and_image_payload, printable_limit: :infinity, limit: :infinity) =~
             "shot-2.png"

    plain_subtype_image =
      root_envelope(connect, "Ev-human-plain-file")
      |> put_in(["event", "text"], "")
      |> put_in(["event", "files"], [%{"id" => "F_HUMAN_3", "name" => "shot-3.png"}])
      |> put_in(["event", "ts"], "1787019035.000001")
      |> put_in(["event", "event_ts"], "1787019035.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, plain_subtype_image) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, plain_payload, _})
    assert inspect(plain_payload, printable_limit: :infinity, limit: :infinity) =~ "shot-3.png"

    malformed_file_share =
      root_envelope(connect, "Ev-human-empty-file-share")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "no file maps")
      |> put_in(["event", "files"], [])
      |> put_in(["event", "ts"], "1787019036.000001")
      |> put_in(["event", "event_ts"], "1787019036.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, malformed_file_share) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)

    unjoined_file_reply =
      root_envelope(connect, "Ev-human-unjoined-file")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "")
      |> put_in(["event", "files"], [%{"id" => "F_UNJOINED", "name" => "other.png"}])
      |> put_in(["event", "ts"], "1787019037.000001")
      |> put_in(["event", "event_ts"], "1787019037.000001")
      |> put_in(["event", "thread_ts"], "1787019009.000001")

    assert callback(connect, unjoined_file_reply) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)

    identity = [
      connect["group_id"],
      connect["connect_id"],
      connect["workspace_id"],
      connect["bot_user_id"],
      connect["approved_channel_id"],
      root_ts
    ]

    assert :ok = apply(SalixStore.SlackRouterThreadParticipations, :mark_left, identity)

    after_leave =
      image_only
      |> Map.put("event_id", "Ev-human-file-after-leave")
      |> put_in(["event", "ts"], "1787019038.000001")
      |> put_in(["event", "event_ts"], "1787019038.000001")

    assert callback(connect, after_leave) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
  end

  test "human file-only direct message is admitted as a command", %{connect: connect} do
    dm =
      root_envelope(connect, "Ev-human-dm-file-only")
      |> put_in(["event", "channel"], "D_HUMAN_FILE_DM")
      |> put_in(["event", "channel_type"], "im")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "")
      |> put_in(["event", "files"], [%{"id" => "F_DM_1", "name" => "dm-shot.png"}])
      |> put_in(["event", "ts"], "1787019039.000001")
      |> put_in(["event", "event_ts"], "1787019039.000001")

    assert callback(connect, dm) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, dm_payload, _})
    assert inspect(dm_payload, printable_limit: :infinity, limit: :infinity) =~ "dm-shot.png"
  end

  test "leaving a command thread blocks human and peer continuations until a human mention", %{
    connect: connect
  } do
    root = human_mention_envelope(connect, "Ev-leave-root", "1787019060.000001")
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    identity = [
      connect["group_id"],
      connect["connect_id"],
      connect["workspace_id"],
      connect["bot_user_id"],
      root["event"]["channel"],
      root["event"]["ts"]
    ]

    assert :ok = apply(SalixStore.SlackRouterThreadParticipations, :mark_left, identity)

    peer = bot_reply_envelope(connect, "Ev-left-peer", "1787019061.000001", root["event"]["ts"])

    human =
      human_mention_envelope(connect, "Ev-left-human", "1787019062.000001")
      |> put_in(["event", "type"], "message")
      |> put_in(["event", "text"], "we are talking to each other")
      |> put_in(["event", "thread_ts"], root["event"]["ts"])

    peer_mention =
      peer
      |> Map.put("event_id", "Ev-left-peer-mention")
      |> put_in(["event", "ts"], "1787019062.000002")
      |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> still here?")

    for event <- [human, peer, peer_mention] do
      assert callback(connect, event) == {:error, :ignored}
      settle_refute_receive({:explicit_mention_delivery, _, _, _})
    end

    assert apply(SalixStore.SlackRouterThreadParticipations, :status, identity) == :left

    mention =
      human_mention_envelope(connect, "Ev-return-human", "1787019063.000001")
      |> put_in(["event", "thread_ts"], root["event"]["ts"])

    assert callback(connect, mention) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    assert apply(SalixStore.SlackRouterThreadParticipations, :status, identity) == :participating

    peer = bot_reply_envelope(connect, "Ev-return-peer", "1787019064.000001", root["event"]["ts"])
    assert callback(connect, peer) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
  end

  for subtype <- ["", "bot_message", "file_share"] do
    test "a peer's #{inspect(subtype)} file reply continues a human command on a projected Triage thread",
         %{connect: connect} do
      {root, scope, identity} = projected_triage_thread!(connect)

      command =
        human_mention_envelope(connect, "Ev-human-enlists-router", "1787019001.000001")
        |> put_in(["event", "thread_ts"], root["event"]["ts"])

      assert callback(connect, command) == {:ok, :accepted}
      settle_receive({:explicit_mention_delivery, _, _, _})

      reply =
        bot_reply_envelope(connect, "Ev-peer-patch", "1787019002.000001", root["event"]["ts"])
        |> put_in(["event", "subtype"], unquote(subtype))
        |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> apply the attached patch")
        |> put_in(["event", "files"], [%{"id" => "F_PATCH", "name" => "change.patch"}])

      assert callback(connect, reply) == {:ok, :accepted}
      settle_receive({:explicit_mention_delivery, _, payload, delivery_opts})
      assert inspect(payload, printable_limit: :infinity, limit: :infinity) =~ "change.patch"
      assert payload.trusted_origin["provider_context"]["app_authored"] == true
      assert ThreadRouteOwner.verify_claim(scope, :triage, identity) == {:ok, :triage}

      # Slack also sends app_mention for the same message. Admission must not
      # use a second source identity at the Agent's durable deduplication seam.
      mention =
        reply
        |> Map.put("event_id", "Ev-peer-patch-mention")
        |> put_in(["event", "type"], "app_mention")

      assert callback(connect, mention) == {:ok, :accepted}
      {:ok, conversation} = SalixIM.RouterConversationInput.ensure(connect["group_id"])

      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(
          connect["group_id"],
          conversation["conversation_id"]
        )

      assert Enum.count(messages, &(&1["source_message_id"] == delivery_opts[:source_message_id])) ==
               1

      settle_refute_receive({:explicit_mention_delivery, _, _, _}, 100)
    end
  end

  test "peer file-only messages are delivered as content, and own file echoes stay inert", %{
    connect: connect
  } do
    root = human_mention_envelope(connect, "Ev-file-only-root", "1787019040.000001")
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    reply =
      bot_reply_envelope(connect, "Ev-file-only", "1787019041.000001", root["event"]["ts"])
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "")
      |> put_in(["event", "files"], [%{"id" => "F_ONLY", "name" => "result.txt"}])

    assert callback(connect, reply) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, payload, _})
    assert inspect(payload, printable_limit: :infinity, limit: :infinity) =~ "result.txt"

    own_reply =
      reply
      |> Map.put("event_id", "Ev-own-file-only")
      |> put_in(["event", "ts"], "1787019042.000001")
      |> put_in(["event", "bot_id"], connect["bot_id"])
      |> put_in(["event", "app_id"], connect["app_id"])

    assert callback(connect, own_reply) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  # The older Slack triage knows no pause: an AI colleague's
  # Group (`operator`) has no authority there, so it neither takes in nor
  # answers anything, and what it took in before no longer holds.
  test "an AI colleague's Group ignores ambient messages when not on group triage", %{
    connect: connect
  } do
    mark_operator!(connect)

    ambient = root_envelope(connect, "Ev-operator-ambient")
    assert callback(connect, ambient) == {:error, :ignored}
    assert CasRecord.get(receipt_key(connect, ambient)) == {:error, :not_found}
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  # A thread the older triage owned before the Group became an AI
  # colleague's: a reply there takes the ordinary path, never an error, and a
  # person's mention still reaches the Router.
  test "an AI colleague's thread the older triage owned answers its replies the ordinary way",
       %{connect: connect} do
    {root, _scope, _identity} = projected_triage_thread!(connect)

    mark_operator!(connect)

    peer =
      bot_reply_envelope(connect, "Ev-operator-peer", "1787019002.000001", root["event"]["ts"])

    assert callback(connect, peer) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}

    mention =
      human_mention_envelope(connect, "Ev-operator-mention", "1787019003.000001")
      |> put_in(["event", "thread_ts"], root["event"]["ts"])

    assert callback(connect, mention) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, agent_id, _payload, _opts})
    assert agent_id == connect["inbound_agent_id"]
  end

  test "Router participation is scoped to the exact channel", %{connect: connect} do
    root = human_mention_envelope(connect, "Ev-participation-scope", "1787019040.000001")
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    other_channel =
      bot_reply_envelope(
        connect,
        "Ev-other-channel-peer",
        "1787019041.000001",
        root["event"]["ts"]
      )
      |> put_in(["event", "channel"], "C_OTHER_CHANNEL")

    assert callback(connect, other_channel) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  test "this app's own reply never continues its own thread", %{connect: connect} do
    root = human_mention_envelope(connect, "Ev-self-reply-root", "1787019050.000001")
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    own_reply =
      connect
      |> bot_reply_envelope("Ev-self-reply", "1787019051.000001", root["event"]["ts"])
      |> put_in(["event", "bot_id"], connect["bot_id"])
      |> put_in(["event", "app_id"], connect["app_id"])

    assert callback(connect, own_reply) == {:error, :ignored}
    settle_receive({:mirrored, %{"message_ts" => "1787019051.000001"}})
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  test "ordinary replies to an explicit human command remain command continuations", %{
    connect: connect
  } do
    root = human_mention_envelope(connect, "Ev-command-root", "1787019030.000001")
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    reply =
      root_envelope(connect, "Ev-command-continuation")
      |> put_in(["event", "text"], "再补充一个条件")
      |> put_in(["event", "ts"], "1787019031.000001")
      |> put_in(["event", "event_ts"], "1787019031.000001")
      |> put_in(["event", "thread_ts"], root["event"]["ts"])

    assert callback(connect, reply) == {:ok, :accepted}
    settle_receive({:mirrored, %{"message_ts" => "1787019031.000001"}})
    settle_receive({:explicit_mention_delivery, _, payload, _opts})
    assert payload.content =~ "\nbot_mentioned=false\n"
    assert ThreadRouteOwner.lookup(route_scope(connect, root)) == {:ok, :legacy}
    refute_received {:triage_consumer_called, _, _}
  end

  test "a human thread_broadcast mention reaches the Router in the parent thread and deduplicates twin callbacks",
       %{connect: connect} do
    root_ts = "1787019070.000001"
    reply_ts = "1787019071.000001"

    broadcast =
      connect
      |> root_envelope("Ev-broadcast-mention-msg")
      |> put_in(["event", "subtype"], "thread_broadcast")
      |> put_in(["event", "text"], "这个日程之后都取消吧 <@#{connect["bot_user_id"]}>")
      |> put_in(["event", "ts"], reply_ts)
      |> put_in(["event", "event_ts"], reply_ts)
      |> put_in(["event", "thread_ts"], root_ts)
      |> put_in(["event", "root"], %{"ts" => root_ts, "thread_ts" => root_ts})

    assert callback(connect, broadcast) == {:ok, :accepted}
    settle_receive({:mirrored, %{"message_ts" => ^reply_ts}})
    settle_receive({:explicit_mention_delivery, agent_id, payload, delivery_opts})
    assert agent_id == connect["inbound_agent_id"]
    assert payload.content =~ "thread #{root_ts}"

    assert ThreadRouteOwner.lookup(
             route_scope(connect, put_in(broadcast, ["event", "thread_ts"], root_ts))
           ) == {:ok, :legacy}

    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(connect["group_id"])

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    delivered =
      Enum.find(messages, &(&1["source_message_id"] == delivery_opts[:source_message_id]))

    assert delivered["metadata"]["thread_ts"] == root_ts
    assert delivered["metadata"]["message_ts"] == reply_ts

    # If Slack also sends a twin `app_mention` carrying `thread_broadcast` for
    # the same message, durable deduplication collapses it to one delivery.
    twin_mention =
      broadcast
      |> Map.put("event_id", "Ev-broadcast-mention-app")
      |> put_in(["event", "type"], "app_mention")

    assert callback(connect, twin_mention) == {:ok, :accepted}

    {:ok, messages_after_twin} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    assert Enum.count(
             messages_after_twin,
             &(&1["source_message_id"] == delivery_opts[:source_message_id])
           ) == 1

    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 100)

    # A thread_broadcast omitting top-level `thread_ts` still falls back to `root`.
    root_only_ts = "1787019072.000001"

    root_only_broadcast =
      broadcast
      |> Map.put("event_id", "Ev-broadcast-mention-root-only")
      |> update_in(["event"], &Map.delete(&1, "thread_ts"))
      |> put_in(["event", "ts"], root_only_ts)
      |> put_in(["event", "event_ts"], root_only_ts)
      |> put_in(["event", "root"], %{"ts" => root_ts})

    assert callback(connect, root_only_broadcast) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, root_only_payload, root_only_opts})
    assert root_only_payload.content =~ "thread #{root_ts}"

    {:ok, messages_after_root_only} =
      SalixIM.Conversations.list_group_conversation_messages(
        connect["group_id"],
        conversation["conversation_id"]
      )

    root_only_delivered =
      Enum.find(
        messages_after_root_only,
        &(&1["source_message_id"] == root_only_opts[:source_message_id])
      )

    assert root_only_delivered["metadata"]["thread_ts"] == root_ts
    assert root_only_delivered["metadata"]["message_ts"] == root_only_ts
  end

  test "a human thread_broadcast reply continues an owned thread and respects leave and recipient checks",
       %{connect: connect} do
    root = human_mention_envelope(connect, "Ev-broadcast-cont-root", "1787019080.000001")
    root_ts = root["event"]["ts"]
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})

    continuation =
      connect
      |> root_envelope("Ev-broadcast-cont-reply")
      |> put_in(["event", "subtype"], "thread_broadcast")
      |> put_in(["event", "text"], "同步到频道给大家看一下")
      |> put_in(["event", "ts"], "1787019081.000001")
      |> put_in(["event", "event_ts"], "1787019081.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, continuation) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, cont_payload, _})
    assert cont_payload.content =~ "thread #{root_ts}"

    other_recipient =
      continuation
      |> Map.put("event_id", "Ev-broadcast-cont-other")
      |> put_in(["event", "ts"], "1787019082.000001")
      |> put_in(["event", "event_ts"], "1787019082.000001")
      |> put_in(["event", "text"], "<@U_SOMEONE_ELSE> 你看一下这个")

    assert callback(connect, other_recipient) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)

    identity = [
      connect["group_id"],
      connect["connect_id"],
      connect["workspace_id"],
      connect["bot_user_id"],
      root["event"]["channel"],
      root_ts
    ]

    assert :ok = apply(SalixStore.SlackRouterThreadParticipations, :mark_left, identity)

    left_broadcast =
      continuation
      |> Map.put("event_id", "Ev-broadcast-cont-left")
      |> put_in(["event", "ts"], "1787019083.000001")
      |> put_in(["event", "event_ts"], "1787019083.000001")

    assert callback(connect, left_broadcast) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)

    return_broadcast =
      left_broadcast
      |> Map.put("event_id", "Ev-broadcast-cont-return")
      |> put_in(["event", "ts"], "1787019084.000001")
      |> put_in(["event", "event_ts"], "1787019084.000001")
      |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> 回来继续处理")

    assert callback(connect, return_broadcast) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, return_payload, _})
    assert return_payload.content =~ "thread #{root_ts}"
    assert apply(SalixStore.SlackRouterThreadParticipations, :status, identity) == :participating
  end

  test "a human thread_broadcast mention is admitted on a non-provisioned connect while plain message mentions stay ignored",
       %{connect: connect} do
    legacy_connect =
      update_connect!(connect, %{
        "triage_provisioned_at" => nil,
        "approved_channel_id" => nil,
        "triage_enabled" => false
      })

    root_ts = "1787019090.000001"
    reply_ts = "1787019091.000001"

    broadcast =
      legacy_connect
      |> root_envelope("Ev-legacy-broadcast-mention")
      |> put_in(["event", "channel"], "C_LEGACY_CHANNEL")
      |> put_in(["event", "subtype"], "thread_broadcast")
      |> put_in(["event", "text"], "取消这个安排 <@#{legacy_connect["bot_user_id"]}>")
      |> put_in(["event", "ts"], reply_ts)
      |> put_in(["event", "event_ts"], reply_ts)
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(legacy_connect, broadcast) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, agent_id, payload, _opts})
    assert agent_id == legacy_connect["inbound_agent_id"]
    assert payload.content =~ "thread #{root_ts}"

    plain_message_mention =
      legacy_connect
      |> root_envelope("Ev-legacy-plain-msg-mention")
      |> put_in(["event", "channel"], "C_LEGACY_CHANNEL")
      |> put_in(["event", "text"], "<@#{legacy_connect["bot_user_id"]}> plain message")
      |> put_in(["event", "ts"], "1787019092.000001")
      |> put_in(["event", "event_ts"], "1787019092.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(legacy_connect, plain_message_mention) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
  end

  test "ignored Slack callbacks emit closed-set reason_class and non-PII shape while keeping {:error, :ignored}",
       %{connect: connect} do
    previous_sink = SystemsRuntime.get_env(:salix_im, :diagnostic_sink)
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_im, :diagnostic_sink, fn diagnostic ->
      SystemsRuntime.Proc.send(parent, {:slack_diagnostic, diagnostic})
    end)

    on_exit(fn -> restore_env(:salix_im, :diagnostic_sink, previous_sink) end)

    screenshot_file = %{
      "id" => "F_DIAG_SHOT",
      "name" => "capture.png",
      "mimetype" => "image/png",
      "url_private_download" => "https://files.slack.com/files-pri/T1-F1/capture.png"
    }

    # 1. Directed elsewhere on provisioned connect.
    other_mention =
      connect
      |> root_envelope("Ev-diag-directed-elsewhere")
      |> put_in(["event", "text"], "<@U_OTHER_MEMBER> please check")

    assert callback(connect, other_mention) == {:error, :ignored}
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "directed_elsewhere"
    assert diag.author_kind == "human"
    assert diag.has_text == true
    assert diag.has_files == false
    assert diag.is_thread_reply == false
    refute Map.has_key?(diag, :text)

    # 2. Thread explicitly left by router (human file_share screenshot reply without text).
    root_ts = "1787019200.000001"
    root = human_mention_envelope(connect, "Ev-diag-left-root", root_ts)
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    settle_receive({:slack_diagnostic, %{event_type: "slack.message.received"}})
    settle_receive({:slack_diagnostic, %{event_type: "slack.message.delivered"}})
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.accepted"}})

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.mark_left(
               connect["group_id"],
               connect["connect_id"],
               connect["workspace_id"],
               connect["bot_user_id"],
               root["event"]["channel"],
               root_ts
             )

    left_file_reply =
      connect
      |> root_envelope("Ev-diag-thread-left-file")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "")
      |> put_in(["event", "files"], [screenshot_file])
      |> put_in(["event", "ts"], "1787019201.000001")
      |> put_in(["event", "event_ts"], "1787019201.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, left_file_reply) == {:error, :ignored}
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "thread_left"
    assert diag.event_subtype == "file_share"
    assert diag.author_kind == "human"
    assert diag.has_text == false
    assert diag.has_files == true
    assert diag.is_thread_reply == true

    # 3. Own bot message echo on provisioned connect.
    own_bot_reply =
      connect
      |> root_envelope("Ev-diag-own-bot")
      |> put_in(["event", "user"], connect["bot_user_id"])
      |> put_in(["event", "bot_id"], connect["bot_id"])
      |> put_in(["event", "text"], "router reply")
      |> put_in(["event", "ts"], "1787019202.000001")
      |> put_in(["event", "event_ts"], "1787019202.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, own_bot_reply) == {:error, :ignored}
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "own_bot_message"
    assert diag.author_kind == "own_bot"
    assert diag.is_thread_reply == true

    # 4. Unowned thread file_share reply on provisioned connect falls back to ambient observation.
    unowned_file_reply =
      connect
      |> root_envelope("Ev-diag-triage-ambient")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "")
      |> put_in(["event", "files"], [screenshot_file])
      |> put_in(["event", "ts"], "1787019203.000002")
      |> put_in(["event", "event_ts"], "1787019203.000002")
      |> put_in(["event", "thread_ts"], "1787019203.000001")

    assert callback(connect, unowned_file_reply) == {:error, :ignored}
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "triage_ambient_observation"
    assert diag.event_subtype == "file_share"
    assert diag.author_kind == "human"
    assert diag.has_text == false
    assert diag.has_files == true
    assert diag.is_thread_reply == true

    # 5. Unsupported subtype (/me) stays ignored and is classified as unsupported_event.
    me_message =
      connect
      |> root_envelope("Ev-diag-me-message")
      |> put_in(["event", "subtype"], "me_message")
      |> put_in(["event", "text"], "waves")
      |> put_in(["event", "ts"], "1787019204.000001")
      |> put_in(["event", "event_ts"], "1787019204.000001")

    assert callback(connect, me_message) == {:error, :ignored}
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "unsupported_event"
    assert diag.event_subtype == "me_message"
    assert diag.author_kind == "human"
    assert diag.has_text == true
    assert diag.has_files == false

    # 6. Malformed file_share carrying text but empty files list is classified as inadmissible_message.
    malformed_file_share =
      connect
      |> root_envelope("Ev-diag-malformed-file-share")
      |> put_in(["event", "subtype"], "file_share")
      |> put_in(["event", "text"], "caption without files")
      |> put_in(["event", "files"], [])
      |> put_in(["event", "ts"], "1787019205.000001")
      |> put_in(["event", "event_ts"], "1787019205.000001")

    assert callback(connect, malformed_file_share) == {:error, :ignored}
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "inadmissible_message"
    assert diag.event_subtype == "file_share"
    assert diag.has_text == true
    assert diag.has_files == false

    # 7. Unrelated channel message on a non-provisioned legacy connect emits not_relevant.
    legacy_connect =
      update_connect!(connect, %{
        "triage_provisioned_at" => nil,
        "approved_channel_id" => nil,
        "triage_enabled" => false
      })

    chatter =
      legacy_connect
      |> root_envelope("Ev-diag-legacy-not-relevant")
      |> put_in(["event", "channel"], "C_LEGACY_CHANNEL")
      |> put_in(["event", "text"], "ordinary channel chatter")
      |> put_in(["event", "ts"], "1787019206.000001")
      |> put_in(["event", "event_ts"], "1787019206.000001")

    assert callback(legacy_connect, chatter) == {:error, :ignored}
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "not_relevant"
    assert diag.author_kind == "human"
    assert diag.has_text == true
    assert diag.has_files == false
    assert diag.is_thread_reply == false
  end

  test "same-app bot reply on a provisioned legacy thread stays observation-only and rejected callbacks bound subtype",
       %{connect: connect} do
    previous_sink = SystemsRuntime.get_env(:salix_im, :diagnostic_sink)
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_im, :diagnostic_sink, fn diagnostic ->
      SystemsRuntime.Proc.send(parent, {:slack_diagnostic, diagnostic})
    end)

    on_exit(fn -> restore_env(:salix_im, :diagnostic_sink, previous_sink) end)

    root_ts = "1787019300.000001"
    root = human_mention_envelope(connect, "Ev-same-app-root", root_ts)
    assert callback(connect, root) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    settle_receive({:slack_diagnostic, %{event_type: "slack.message.received"}})
    settle_receive({:slack_diagnostic, %{event_type: "slack.message.delivered"}})
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.accepted"}})

    same_app_other_bot =
      connect
      |> root_envelope("Ev-same-app-other-bot")
      |> put_in(["event", "user"], "U_OTHER_DRIVER")
      |> put_in(["event", "bot_id"], "B_OTHER_DRIVER")
      |> put_in(["event", "app_id"], connect["app_id"])
      |> put_in(["event", "subtype"], "bot_message")
      |> put_in(["event", "text"], "same-app driver reply")
      |> put_in(["event", "ts"], "1787019301.000001")
      |> put_in(["event", "event_ts"], "1787019301.000001")
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, same_app_other_bot) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diag})
    assert diag.reason_class == "own_bot_message"
    assert diag.author_kind == "bot"

    # Unauthenticated callbacks with arbitrary string or non-scalar map subtypes must
    # collapse cleanly to "other" without raising or leaking payload contents.
    forged_string =
      connect
      |> root_envelope("Ev-forged-subtype")
      |> put_in(["event", "subtype"], "forged_attacker_subtype_pii")

    assert ProviderHTTP.handle_slack_event(
             connect,
             forged_string,
             [
               {"x-slack-request-timestamp",
                Integer.to_string(SystemsClock.system_time(:second))},
               {"x-slack-signature", "v0=invalid"}
             ],
             Jason.encode!(forged_string)
           ) == {:error, :invalid_signature}

    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.rejected"} = rejected_diag})
    assert rejected_diag.reason_class == "invalid_signature"
    assert rejected_diag.event_subtype == "other"

    forged_map =
      connect
      |> root_envelope("Ev-forged-map-subtype")
      |> put_in(["event", "subtype"], %{"secret" => "pii"})
      |> put_in(["event", "text"], %{"secret" => "pii"})

    assert ProviderHTTP.handle_slack_event(
             connect,
             forged_map,
             [
               {"x-slack-request-timestamp",
                Integer.to_string(SystemsClock.system_time(:second))},
               {"x-slack-signature", "v0=invalid"}
             ],
             Jason.encode!(forged_map)
           ) == {:error, :invalid_signature}

    settle_receive({:slack_diagnostic, %{event_type: "slack.callback.rejected"} = map_diag})
    assert map_diag.reason_class == "invalid_signature"
    assert map_diag.event_subtype == "other"
    assert map_diag.has_text == false
  end

  test "question card press whose synthetic answer is ignored leaves the Slack card unanswered",
       %{connect: connect} do
    connect_without_bot_user = update_connect!(connect, %{"bot_user_id" => ""})
    card_ts = "1787019400.000001"
    thread_ts = "1787019400.000000"

    payload = %{
      "type" => "block_actions",
      "api_app_id" => connect_without_bot_user["app_id"],
      "team" => %{"id" => connect_without_bot_user["workspace_id"]},
      "user" => %{"id" => "U_CARD_HUMAN"},
      "channel" => %{"id" => connect_without_bot_user["approved_channel_id"]},
      "message" => %{
        "ts" => card_ts,
        "thread_ts" => thread_ts,
        "text" => "Choose an option",
        "blocks" => []
      },
      "actions" => [
        %{
          "action_id" => "bft_question_send",
          "action_ts" => "1787019401.000001",
          "value" => Jason.encode!(%{"l" => ["Proceed"], "k" => "en"})
        }
      ],
      "state" => %{
        "values" => %{
          "bft_question_actions" => %{
            "bft_question_pick" => %{
              "selected_option" => %{
                "value" => "0",
                "text" => %{"type" => "plain_text", "text" => "Proceed"}
              }
            }
          }
        }
      }
    }

    raw = URI.encode_query(%{"payload" => Jason.encode!(payload)})
    timestamp = SystemsClock.system_time(:second)

    mac =
      :crypto.mac(
        :hmac,
        :sha256,
        connect_without_bot_user["signing_secret"],
        "v0:#{timestamp}:#{raw}"
      )
      |> Base.encode16(case: :lower)

    headers = [
      {"x-slack-request-timestamp", Integer.to_string(timestamp)},
      {"x-slack-signature", "v0=" <> mac}
    ]

    assert ProviderHTTP.handle_slack_interaction(
             connect_without_bot_user["app_id"],
             payload,
             headers,
             raw
           ) == {:error, {:ignored, :question_answer_not_routed}}

    settle_refute_receive({:slack_write, "/api/chat.update", _}, 50)
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
  end

  for name <- ["notion_owner_table", "jenkins_mcp"] do
    fixture_path = Path.join([__DIR__, "fixtures", "slack_recipient_incident", name <> ".json"])
    @external_resource fixture_path
    fixture = fixture_path |> File.read!() |> Jason.decode!()

    @tag incident_replay: true
    test "sanitized #{name} conversation cannot wake a previously participating Bridge", %{
      connect: connect
    } do
      fixture = unquote(Macro.escape(fixture))
      connect = incident_connect!(connect, fixture["route_evidence"])

      # The archive and incident-time SQL prove this state. Rehydrate it in
      # PostgreSQL; recorded bot replies are context, not a new LLM execution.
      assert :ok =
               SalixStore.SlackRouterThreadParticipations.mark_participating(
                 connect["group_id"],
                 connect["connect_id"],
                 connect["workspace_id"],
                 connect["bot_user_id"],
                 fixture["trigger"]["channel"],
                 fixture["root_thread_ts"]
               )

      for {event, index} <- Enum.with_index(fixture["history"]) do
        envelope = incident_envelope(connect, event, "#{fixture["name"]}-history-#{index}")
        result = callback(connect, envelope)
        assert result in [{:ok, :accepted}, {:error, :ignored}]
        settle_receive({:mirrored, %{"message_ts" => message_ts}})
        assert message_ts == event["ts"]

        if result == {:ok, :accepted} do
          settle_receive({:explicit_mention_delivery, _, _, _})
        end
      end

      assert_incident_ignored(connect, fixture)

      # A synthetic positive control: an unaddressed continuation is still
      # admitted. Drop blocks too, so this is genuinely an unmentioned message.
      continuation =
        fixture["trigger"]
        |> Map.put("text", "继续整理刚才的内容")
        |> Map.delete("blocks")
        |> Map.put("ts", "1700200000.000001")
        |> Map.put("event_ts", "1700200000.000001")
        |> then(&incident_envelope(connect, &1, "#{fixture["name"]}-ordinary-continuation"))

      assert callback(connect, continuation) == {:ok, :accepted}
      settle_receive({:explicit_mention_delivery, _, _, _})
    end
  end

  # The production incident: a person hands a thread this Router speaks in to
  # another app, that app posts 17 replies, and people ask follow-ups without
  # a mention. Every reply and follow-up used to reach the Router.
  for path <- [:legacy_owner, :participating_triage, :participating_unbound, :non_provisioned],
      shape <- [:named, :bot_id] do
    @tag handoff_path: path, handoff_shape: shape
    test "#{path}/#{shape}: a thread handed to another app is quiet from that app's first reply",
         %{connect: connect, handoff_path: path, handoff_shape: shape} do
      on_group_slack_triage!(connect)
      {connect, root_ts, identity} = handoff_thread!(connect, path)
      ts = fn offset -> "1787020#{String.pad_leading(to_string(offset), 3, "0")}.000001" end

      # Before the handoff, an unmentioned reply continues the thread.
      before = thread_reply(connect, "Ev-handoff-before", ts.(1), root_ts, "先补充一个背景")
      assert callback(connect, before) == {:ok, :accepted}
      settle_receive({:explicit_mention_delivery, _, _, _})

      address =
        thread_reply(connect, "Ev-handoff-address", ts.(2), root_ts, "<@U_HANDOFF_APP> 这个线程交给你")

      assert callback(connect, address) == {:error, :ignored}
      assert participation(identity, :status) == :participating

      for index <- 1..17 do
        form =
          if shape == :named, do: Enum.at([:user, :bot_profile], rem(index, 2)), else: :bot_id

        reply =
          handoff_app_reply(connect, "Ev-handoff-app-#{index}", ts.(10 + index), root_ts, form)

        reply_ts = reply["event"]["ts"]
        assert callback(connect, reply) == {:error, :ignored}
        settle_receive({:mirrored, %{"message_ts" => ^reply_ts}})
        assert participation(identity, :status) == :yielded
      end

      for index <- 1..3 do
        follow_up =
          thread_reply(
            connect,
            "Ev-handoff-follow-#{index}",
            ts.(40 + index),
            root_ts,
            "那第 #{index} 步呢"
          )

        assert callback(connect, follow_up) == {:error, :ignored}
      end

      settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)

      # Group triage could hand a batch to the Router, so it reads none of the
      # yielded thread: no follow-up and no app reply.
      assert triage_batch_count() == 0

      # One bounded `bots.info` read resolves a bare bot ID while the handoff is
      # pending. A reply that names its bot user needs none.
      bot_reads = if shape == :bot_id, do: [{:bots_info, "B_HANDOFF_APP"}], else: []
      assert bots_info_reads() == bot_reads

      # The other app's mention still arrives, and restores nothing.
      app_mention =
        connect
        |> handoff_app_reply("Ev-handoff-app-mention", ts.(50), root_ts, :user)
        |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> 需要你确认一下")

      assert callback(connect, app_mention) == {:ok, :accepted}
      settle_receive({:explicit_mention_delivery, _, _, _})
      assert participation(identity, :status) == :yielded

      quiet = handoff_app_reply(connect, "Ev-handoff-app-quiet", ts.(51), root_ts, :user)
      assert callback(connect, quiet) == {:error, :ignored}
      settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
    end
  end

  test "addressing a colleague, an app that never replies, a relay, or the Router too hands nothing over",
       %{connect: connect} do
    {connect, root_ts, identity} = handoff_thread!(connect, :legacy_owner)
    ts = fn offset -> "1787021#{String.pad_leading(to_string(offset), 3, "0")}.000001" end

    accepted = fn envelope ->
      assert callback(connect, envelope) == {:ok, :accepted}
      settle_receive({:explicit_mention_delivery, _, _, _})
      assert participation(identity, :status) == :participating
    end

    # A person asks a colleague, the colleague answers, and the thread goes on.
    colleague = thread_reply(connect, "Ev-colleague-ask", ts.(1), root_ts, "<@U_COLLEAGUE> 你怎么看")
    assert callback(connect, colleague) == {:error, :ignored}
    assert participation(identity, :pending_recipient_id) == "U_COLLEAGUE"

    connect
    |> thread_reply("Ev-colleague-answer", ts.(2), root_ts, "我觉得可以")
    |> put_in(["event", "user"], "U_COLLEAGUE")
    |> accepted.()

    accepted.(thread_reply(connect, "Ev-colleague-follow", ts.(3), root_ts, "好，那继续"))

    # An app that was addressed and has not replied took nothing over. A relay
    # that is not that app, and a bot nobody can verify, confirm nothing.
    app_ask = thread_reply(connect, "Ev-app-ask", ts.(4), root_ts, "<@U_HANDOFF_APP> 你来看看")
    assert callback(connect, app_ask) == {:error, :ignored}
    assert participation(identity, :pending_recipient_id) == "U_HANDOFF_APP"
    accepted.(thread_reply(connect, "Ev-app-unanswered", ts.(5), root_ts, "先不等它了"))
    accepted.(bot_reply_envelope(connect, "Ev-relay", ts.(6), root_ts))

    connect
    |> bot_reply_envelope("Ev-unverifiable", ts.(7), root_ts)
    |> put_in(["event", "bot_id"], "B_UNVERIFIABLE")
    |> accepted.()

    assert bots_info_reads() == [
             {:bots_info, "B_OTHER_BOT"},
             {:bots_info, "B_UNVERIFIABLE"}
           ]

    # An earlier reply of the addressed app, delivered late, is not an answer.
    accepted.(handoff_app_reply(connect, "Ev-app-earlier", "1787021003.500000", root_ts, :user))

    # Naming the Router too keeps the thread with it: the pending handoff ends,
    # and the app's reply is ordinary input again.
    connect
    |> human_mention_envelope("Ev-mixed", ts.(8))
    |> put_in(["event", "thread_ts"], root_ts)
    |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> <@U_HANDOFF_APP> 你们一起看")
    |> accepted.()

    assert participation(identity, :pending_recipient_id) == nil
    accepted.(handoff_app_reply(connect, "Ev-app-after-mixed", ts.(9), root_ts, :user))
  end

  test "a yield survives late and repeated callbacks, and only a later human mention ends it",
       %{connect: connect} do
    {connect, root_ts, identity} = handoff_thread!(connect, :participating_unbound)
    ts = fn offset -> "1787022#{String.pad_leading(to_string(offset), 3, "0")}.000001" end
    address = thread_reply(connect, "Ev-yield-address", ts.(10), root_ts, "<@U_HANDOFF_APP> 你接手")
    reply = handoff_app_reply(connect, "Ev-yield-reply", ts.(20), root_ts, :user)

    assert callback(connect, address) == {:error, :ignored}
    assert callback(connect, reply) == {:error, :ignored}
    assert participation(identity, :status) == :yielded

    # Slack redelivers the address and the reply; an earlier reply and an
    # earlier human mention arrive late. None restores the Router.
    for {envelope, result} <- [
          {Map.put(address, "event_id", "Ev-yield-address-retry"), {:error, :ignored}},
          {Map.put(reply, "event_id", "Ev-yield-reply-retry"), {:error, :ignored}},
          {handoff_app_reply(connect, "Ev-yield-early-reply", ts.(5), root_ts, :user),
           {:error, :ignored}},
          {connect
           |> human_mention_envelope("Ev-yield-early-mention", ts.(15))
           |> put_in(["event", "thread_ts"], root_ts), {:ok, :accepted}}
        ] do
      assert callback(connect, envelope) == result
      assert participation(identity, :status) == :yielded
    end

    settle_receive({:explicit_mention_delivery, _, _, _})
    late = thread_reply(connect, "Ev-yield-still-quiet", ts.(25), root_ts, "还在吗")
    assert callback(connect, late) == {:error, :ignored}
    settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)

    # A person mentions the Router after the yield: it continues again.
    mention =
      connect
      |> human_mention_envelope("Ev-yield-return", ts.(30))
      |> put_in(["event", "thread_ts"], root_ts)

    assert callback(connect, mention) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    assert participation(identity, :status) == :participating

    # The old address, redelivered after that mention, cannot hand over again.
    assert callback(connect, Map.put(address, "event_id", "Ev-yield-address-late")) ==
             {:error, :ignored}

    assert participation(identity, :pending_recipient_id) == nil
    after_return = handoff_app_reply(connect, "Ev-yield-after-return", ts.(40), root_ts, :user)
    assert callback(connect, after_return) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    assert participation(identity, :status) == :participating
  end

  # The addressed app often answers the person first ("<@asker> on it"), or
  # posts only a card. Neither is delivered here, and each confirms the handoff.
  for path <- [:participating_triage, :non_provisioned],
      first <- [:addresses_asker, :blocks_only] do
    @tag handoff_path: path, first_reply: first
    test "#{path}/#{first}: the app's first post confirms the handoff though nothing delivers it",
         %{connect: connect, handoff_path: path, first_reply: first} do
      on_group_slack_triage!(connect)
      {connect, root_ts, identity} = handoff_thread!(connect, path)
      ts = fn offset -> "1787025#{String.pad_leading(to_string(offset), 3, "0")}.000001" end

      address =
        thread_reply(connect, "Ev-first-address", ts.(1), root_ts, "<@U_HANDOFF_APP> 这个线程交给你")

      assert callback(connect, address) == {:error, :ignored}
      reply = handoff_app_reply(connect, "Ev-first-reply", ts.(2), root_ts, :user)

      reply =
        case first do
          :addresses_asker ->
            put_in(reply, ["event", "text"], "<@#{address["event"]["user"]}> 已开始处理")

          :blocks_only ->
            reply
            |> put_in(["event", "text"], "")
            |> put_in(["event", "blocks"], [
              %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "处理中"}}
            ])
        end

      parent = SystemsRuntime.Proc.self()
      previous_sink = SystemsRuntime.get_env(:salix_im, :diagnostic_sink)
      on_exit(fn -> restore_env(:salix_im, :diagnostic_sink, previous_sink) end)

      SystemsRuntime.put_env(
        :salix_im,
        :diagnostic_sink,
        &SystemsRuntime.Proc.send(parent, {:slack_diagnostic, &1})
      )

      # The confirming post ends at the yield it made, not at the rule that
      # dropped such a post before.
      assert callback(connect, reply) == {:error, :ignored}
      settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diagnostic})
      assert diagnostic.reason_class == "thread_yielded"
      assert participation(identity, :status) == :yielded

      follow_up = thread_reply(connect, "Ev-first-follow", ts.(3), root_ts, "那下一步呢")
      assert callback(connect, follow_up) == {:error, :ignored}
      settle_receive({:slack_diagnostic, %{event_type: "slack.callback.ignored"} = diagnostic})
      # The provisioned route ends at the yield too, short of group triage.
      if path == :participating_triage, do: assert(diagnostic.reason_class == "thread_yielded")

      # A person's card has no Router content. Group triage reads such a
      # message, and reads none of a yielded thread.
      card = fn event_id, at, thread_ts ->
        connect
        |> thread_reply(event_id, at, thread_ts, "")
        |> put_in(["event", "blocks"], [
          %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "进度表"}}
        ])
      end

      assert callback(connect, card.("Ev-first-card", ts.(4), root_ts)) == {:error, :ignored}
      settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
      assert triage_batch_count() == 0

      # The same card in a thread nobody yielded is read.
      assert callback(connect, card.("Ev-other-card", ts.(6), ts.(5))) == {:error, :ignored}
      assert triage_batch_count() == 1
    end
  end

  test "group triage stores nothing of a thread whose participation it cannot read", %{
    connect: connect
  } do
    on_group_slack_triage!(connect)

    reply =
      thread_reply(connect, "Ev-observe-locked", "1787029002.000001", "1787029001.000001", "谁看一下")

    assert :ok =
             while_participations_locked(fn ->
               SalixIM.GroupTriage.Slack.observe_slack(connect, reply["event"])
             end)

    # The thread may be one the Router left or yielded.
    assert triage_batch_count() == 0

    # The same message is stored when the row can be read.
    assert :ok = SalixIM.GroupTriage.Slack.observe_slack(connect, reply["event"])
    assert triage_batch_count() == 1
  end

  test "a `bots.info` read that fails in transit leaves the reply for the retry",
       %{connect: connect} do
    {connect, root_ts, identity} = handoff_thread!(connect, :participating_unbound)
    ts = fn offset -> "1787026#{String.pad_leading(to_string(offset), 3, "0")}.000001" end
    address = thread_reply(connect, "Ev-down-address", ts.(1), root_ts, "<@U_HANDOFF_APP> 你接手")
    assert callback(connect, address) == {:error, :ignored}

    reply = handoff_app_reply(connect, "Ev-down-reply", ts.(2), root_ts, :bot_id)
    on_exit(fn -> restore_env(:salix_im, :triage_route_bots_info_down, nil) end)
    SystemsRuntime.put_env(:salix_im, :triage_route_bots_info_down, true)

    # Slack could not say who posted: neither delivered nor dropped.
    assert callback(connect, reply) == {:error, :slack_route_unavailable}
    refute_received {:explicit_mention_delivery, _, _, _}
    assert participation(identity, :status) == :participating

    SystemsRuntime.put_env(:salix_im, :triage_route_bots_info_down, false)
    assert callback(connect, reply) == {:error, :ignored}
    assert participation(identity, :status) == :yielded
    assert bots_info_reads() == List.duplicate({:bots_info, "B_HANDOFF_APP"}, 2)
  end

  for error <- ["internal_error", "ratelimited"] do
    test "a `bots.info` HTTP 200 #{error} leaves the reply for the retry", %{connect: connect} do
      {connect, root_ts, identity} = handoff_thread!(connect, :participating_unbound)
      ts = fn offset -> "1787026#{String.pad_leading(to_string(offset), 3, "0")}.000001" end

      address =
        thread_reply(
          connect,
          "Ev-2xx-#{unquote(error)}-address",
          ts.(1),
          root_ts,
          "<@U_HANDOFF_APP> 你接手"
        )

      assert callback(connect, address) == {:error, :ignored}

      reply =
        handoff_app_reply(
          connect,
          "Ev-2xx-#{unquote(error)}-reply",
          ts.(2),
          root_ts,
          :bot_id
        )

      on_exit(fn -> restore_env(:salix_im, :triage_route_bots_info_down, nil) end)
      SystemsRuntime.put_env(:salix_im, :triage_route_bots_info_down, unquote(error))

      # Transient 2xx Slack API errors must be retried, not swallowed as bot_not_found.
      assert callback(connect, reply) == {:error, :slack_route_unavailable}
      refute_received {:explicit_mention_delivery, _, _, _}
      assert participation(identity, :status) == :participating

      SystemsRuntime.put_env(:salix_im, :triage_route_bots_info_down, false)
      assert callback(connect, reply) == {:error, :ignored}
      assert participation(identity, :status) == :yielded
      assert bots_info_reads() == List.duplicate({:bots_info, "B_HANDOFF_APP"}, 2)
    end
  end

  test "an unreadable legacy owner fails the address so Slack retries it", %{connect: connect} do
    {connect, root_ts, identity} = handoff_thread!(connect, :legacy_owner)
    ts = fn offset -> "1787027#{String.pad_leading(to_string(offset), 3, "0")}.000001" end
    address = thread_reply(connect, "Ev-owner-address", ts.(1), root_ts, "<@U_HANDOFF_APP> 你接手")

    owner_key =
      Keys.ctl_im_slack_thread_route_owner(
        connect["group_id"],
        connect["workspace_id"],
        connect["approved_channel_id"],
        root_ts
      )

    assert {:ok, owner} = CasRecord.get(owner_key)
    assert {:ok, _} = CasRecord.update(owner_key, fn _record -> %{"schema" => "unreadable"} end)

    # Only the owner says this Router continues the thread, and it cannot be
    # read: the address is neither recorded nor dropped.
    assert callback(connect, address) == {:error, :slack_route_unavailable}
    assert participation(identity, :pending_recipient_id) == nil

    assert {:ok, _} = CasRecord.update(owner_key, fn _record -> owner end)
    assert callback(connect, address) == {:error, :ignored}
    assert participation(identity, :pending_recipient_id) == "U_HANDOFF_APP"

    reply = handoff_app_reply(connect, "Ev-owner-reply", ts.(2), root_ts, :user)
    assert callback(connect, reply) == {:error, :ignored}
    assert participation(identity, :status) == :yielded
  end

  test "an address that arrives after the Router's later reply hands nothing over",
       %{connect: connect} do
    {connect, root_ts, identity} = handoff_thread!(connect, :participating_unbound)
    ts = fn offset -> "1787028#{String.pad_leading(to_string(offset), 3, "0")}.000001" end
    address = thread_reply(connect, "Ev-late-address", ts.(10), root_ts, "<@U_HANDOFF_APP> 你接手")
    assert callback(connect, address) == {:error, :ignored}
    assert participation(identity, :pending_recipient_id) == "U_HANDOFF_APP"

    # The Router replies after the address: its send records the reply's time.
    {:ok, reply_ts_us} = SalixIM.SlackMessageMirror.Row.slack_ts_micros(ts.(20))

    assert :ok =
             apply(
               SalixStore.SlackRouterThreadParticipations,
               :mark_participating,
               identity ++ [reply_ts_us]
             )

    # Slack delivers the address again, late. The addressed app then posts.
    assert callback(connect, Map.put(address, "event_id", "Ev-late-address-again")) ==
             {:error, :ignored}

    assert participation(identity, :pending_recipient_id) == nil
    app_reply = handoff_app_reply(connect, "Ev-late-app-reply", ts.(30), root_ts, :user)
    assert callback(connect, app_reply) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    assert participation(identity, :status) == :participating
  end

  test "a handoff never overrides a leave, a Task thread, or another channel", %{connect: connect} do
    {connect, root_ts, identity} = handoff_thread!(connect, :participating_unbound)
    channel = connect["approved_channel_id"]
    ts = fn offset -> "1787023#{String.pad_leading(to_string(offset), 3, "0")}.000001" end

    # The same thread timestamp in another channel is another thread.
    for {event_id, at, build} <- [
          {"Ev-other-channel-address", ts.(1),
           &thread_reply(&1, &2, &3, root_ts, "<@U_HANDOFF_APP> 你接手")},
          {"Ev-other-channel-reply", ts.(2), &handoff_app_reply(&1, &2, &3, root_ts, :user)}
        ] do
      envelope =
        connect |> build.(event_id, at) |> put_in(["event", "channel"], "C_OTHER_CHANNEL")

      assert callback(connect, envelope) == {:error, :ignored}
    end

    assert participation(identity, :status) == :participating
    assert participation(identity, :pending_recipient_id) == nil

    # A Task owns its thread: the address records no handoff there.
    task_root = "1787023100.000001"
    task_identity = List.replace_at(identity, 5, task_root)

    assert :ok =
             apply(SalixStore.SlackRouterThreadParticipations, :mark_participating, task_identity)

    {:ok, _binding} =
      CasRecord.create(
        Keys.ctl_im_slack_thread_binding(
          connect["group_id"],
          connect["connect_id"],
          channel,
          task_root
        ),
        %{
          "version" => 3,
          "provider" => "slack",
          "binding_type" => "task",
          "binding_status" => "active",
          "group_id" => connect["group_id"],
          "connect_id" => connect["connect_id"],
          "channel_id" => channel,
          "thread_ts" => task_root,
          "conversation_id" => SalixStore.Ids.new_conversation_id()
        }
      )

    task_address =
      thread_reply(connect, "Ev-task-address", ts.(110), task_root, "<@U_HANDOFF_APP> 你接手")

    assert callback(connect, task_address) == {:error, :ignored}
    assert participation(task_identity, :pending_recipient_id) == nil

    # A leave stays a leave: sends stay blocked, and no yield replaces it.
    assert :ok = apply(SalixStore.SlackRouterThreadParticipations, :mark_left, identity)
    address = thread_reply(connect, "Ev-left-address", ts.(10), root_ts, "<@U_HANDOFF_APP> 你接手")
    assert callback(connect, address) == {:error, :ignored}
    reply = handoff_app_reply(connect, "Ev-left-reply", ts.(11), root_ts, :user)
    assert callback(connect, reply) == {:error, :ignored}
    assert participation(identity, :status) == :left
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  for path <- [:participating_unbound, :non_provisioned] do
    @tag handoff_path: path
    test "#{path}: an unreadable participation store fails the callback so Slack retries it",
         %{connect: connect, handoff_path: path} do
      {connect, root_ts, identity} = handoff_thread!(connect, path)
      ts = fn offset -> "1787024#{String.pad_leading(to_string(offset), 3, "0")}.000001" end

      address =
        thread_reply(connect, "Ev-locked-address", ts.(1), root_ts, "<@U_HANDOFF_APP> 你接手")

      reply = handoff_app_reply(connect, "Ev-locked-reply", ts.(2), root_ts, :user)
      follow_up = thread_reply(connect, "Ev-locked-follow", ts.(3), root_ts, "然后呢")

      locked_results =
        while_participations_locked(fn ->
          Enum.map([address, reply, follow_up], &callback(connect, &1))
        end)

      # Neither delivered nor dropped: each callback is left for the retry.
      assert locked_results == List.duplicate({:error, :slack_route_unavailable}, 3)
      refute_received {:explicit_mention_delivery, _, _, _}
      assert participation(identity, :status) == :participating

      assert Enum.map([address, reply, follow_up], &callback(connect, &1)) ==
               List.duplicate({:error, :ignored}, 3)

      assert participation(identity, :status) == :yielded
      settle_refute_receive({:explicit_mention_delivery, _, _, _}, 50)
    end
  end

  # Runs `fun` while another transaction holds the participation table, so no
  # read or write of it can answer.
  defp while_participations_locked(fun) do
    parent = SystemsRuntime.Proc.self()

    locker =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("LOCK TABLE slack_router_thread_participations IN ACCESS EXCLUSIVE MODE")
          SystemsRuntime.Proc.send(parent, :handoff_participation_locked)

          receive do
            :unlock_handoff_participation -> :ok
          end
        end)
      end)

    receive do
      :handoff_participation_locked -> :ok
    end

    try do
      fun.()
    after
      SystemsRuntime.Proc.send(locker.pid, :unlock_handoff_participation)
      Task.await(locker, :infinity)
    end
  end

  # A thread this Router continues, by each eligibility the ingress knows.
  defp handoff_thread!(connect, path) do
    channel = connect["approved_channel_id"]
    root_ts = if path == :legacy_owner, do: "1787019900.000001", else: "1787019000.000001"

    identity = [
      connect["group_id"],
      connect["connect_id"],
      connect["workspace_id"],
      connect["bot_user_id"],
      channel,
      root_ts
    ]

    connect =
      case path do
        # Only the legacy command owner continues it: no participation row.
        :legacy_owner ->
          root = human_mention_envelope(connect, "Ev-handoff-root", root_ts)
          assert callback(connect, root) == {:ok, :accepted}
          settle_receive({:explicit_mention_delivery, _, _, _})

          Repo.query!("DELETE FROM slack_router_thread_participations WHERE connect_id = $1", [
            connect["connect_id"]
          ])

          connect

        :participating_triage ->
          projected_triage_thread!(connect)
          connect

        :participating_unbound ->
          connect

        :non_provisioned ->
          update_connect!(connect, %{"triage_provisioned_at" => nil, "triage_enabled" => false})
          |> then(&update_connect!(&1, %{"approved_channel_id" => nil}))
          |> Map.put("approved_channel_id", channel)
      end

    if path != :legacy_owner do
      assert :ok =
               apply(SalixStore.SlackRouterThreadParticipations, :mark_participating, identity)
    end

    {connect, root_ts, identity}
  end

  defp thread_reply(connect, event_id, ts, thread_ts, text) do
    connect
    |> root_envelope(event_id)
    |> put_in(["event", "ts"], ts)
    |> put_in(["event", "event_ts"], ts)
    |> put_in(["event", "thread_ts"], thread_ts)
    |> put_in(["event", "text"], text)
  end

  # The three shapes Slack gives an app's post: its bot user in `user`, in
  # `bot_profile`, or a bare `bot_id` that only `bots.info` resolves.
  defp handoff_app_reply(connect, event_id, ts, thread_ts, form) do
    reply =
      connect
      |> bot_reply_envelope(event_id, ts, thread_ts)
      |> put_in(["event", "app_id"], "A_HANDOFF_APP")
      |> put_in(["event", "bot_id"], "B_HANDOFF_APP")

    case form do
      :user ->
        reply
        |> put_in(["event", "user"], "U_HANDOFF_APP")
        |> update_in(["event"], &Map.delete(&1, "subtype"))

      :bot_profile ->
        put_in(reply, ["event", "bot_profile"], %{
          "id" => "B_HANDOFF_APP",
          "app_id" => "A_HANDOFF_APP",
          "user_id" => "U_HANDOFF_APP"
        })

      :bot_id ->
        reply
    end
  end

  defp participation(identity, field) do
    assert {:ok, state} =
             SalixStore.SlackRouterThreadParticipations.lookup_state(identity)

    Map.fetch!(state, field)
  end

  defp triage_batch_count do
    [[count]] = Repo.query!("SELECT count(*) FROM slack_group_triage_batches").rows
    count
  end

  # The `bots.info` reads the Slack stub has answered so far, oldest first.
  defp bots_info_reads do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.filter(messages, &match?({:bots_info, _bot_id}, &1))
  end

  defp incident_connect!(connect, route_attrs) do
    update_connect!(
      connect,
      Map.merge(
        %{
          "workspace_id" => "TINCIDENT",
          "approved_channel_id" => "CINCIDENT",
          "bot_user_id" => "UBRIDGE",
          "bot_id" => "BBRIDGE"
        },
        Map.take(route_attrs, [
          "triage_enabled",
          "triage_provisioned_at",
          "approved_channel_id",
          "connect_generation"
        ])
      )
    )
  end

  defp incident_envelope(connect, event, event_id) do
    connect |> root_envelope(event_id) |> Map.put("event", event)
  end

  defp assert_incident_ignored(connect, fixture) do
    envelope = incident_envelope(connect, fixture["trigger"], "Ev-#{fixture["name"]}-trigger")
    conversation_prefix = Keys.ctl_group_conversations_prefix(connect["group_id"])

    conversations_before =
      Map.filter(S3.Fake.dump(), fn {key, _} -> String.starts_with?(key, conversation_prefix) end)

    # Replay Slack redelivery as well: neither attempt may create a receipt,
    # wake the Router, append to a Task, or create a new Task conversation.
    for _attempt <- 1..2 do
      assert callback(connect, envelope) == {:error, :ignored}
      settle_receive({:mirrored, %{"message_ts" => message_ts}})
      assert message_ts == fixture["trigger"]["ts"]
      refute_received {:explicit_mention_delivery, _, _, _}
      assert CasRecord.get(receipt_key(connect, envelope)) == {:error, :not_found}

      assert Map.filter(S3.Fake.dump(), fn {key, _} ->
               String.starts_with?(key, conversation_prefix)
             end) == conversations_before
    end
  end

  # The tenant moves to Slack group triage, which watches the approved channel.
  defp on_group_slack_triage!(connect) do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
    END $$;
    """)

    {:ok, _source} =
      SalixStore.SlackGroupTriage.upsert_source(%{
        tenant_id: connect["tenant_id"],
        provider: "slack",
        connect_id: connect["connect_id"],
        group_id: connect["group_id"],
        router_agent_id: connect["inbound_agent_id"],
        enabled: true
      })

    {:ok, _chat} =
      SalixStore.SlackGroupTriage.add_or_enable_chat(%{
        tenant_id: connect["tenant_id"],
        provider: "slack",
        connect_id: connect["connect_id"],
        group_id: connect["group_id"],
        chat_id: connect["approved_channel_id"]
      })
  end

  # The Group is an AI colleague's (written by CFT, `operator`).
  defp mark_operator!(connect) do
    assert {:ok, _group} =
             CasRecord.update(Keys.ctl_group(connect["group_id"]), &Map.put(&1, "operator", true))
  end

  defp update_connect!(connect, attrs) do
    assert {:ok, updated} =
             CasRecord.update(
               Keys.ctl_im_connect(connect["group_id"], connect["connect_id"]),
               fn current ->
                 Map.merge(current, attrs)
               end
             )

    updated
  end

  defp callback(connect, envelope) do
    result =
      ProviderHTTP.handle_slack_event(
        connect,
        envelope,
        signed_headers(connect, envelope),
        Jason.encode!(envelope)
      )

    # A 500 or raised exception inside the Plug could be rescued by the
    # production API adapter. Assert in the owning test process after every
    # callback instead, including callbacks that are expected to be ignored.
    refute_received {:unexpected_slack_request, _}
    result
  end

  defp root_envelope(connect, event_id) do
    %{
      "type" => "event_callback",
      "api_app_id" => connect["app_id"],
      "team_id" => connect["workspace_id"],
      "event_id" => event_id,
      "event" => %{
        "type" => "message",
        "user" => "U_TRIAGE_HUMAN",
        "text" => "please review this update",
        "channel" => connect["approved_channel_id"],
        "ts" => "1787019000.000001",
        "event_ts" => "1787019000.000001"
      }
    }
  end

  defp human_mention_envelope(connect, event_id, ts) do
    connect
    |> root_envelope(event_id)
    |> put_in(["event", "type"], "app_mention")
    |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> please help")
    |> put_in(["event", "ts"], ts)
    |> put_in(["event", "event_ts"], ts)
  end

  defp bot_reply_envelope(connect, event_id, ts, thread_ts) do
    connect
    |> root_envelope(event_id)
    |> update_in(["event"], &Map.delete(&1, "user"))
    |> put_in(["event", "subtype"], "bot_message")
    |> put_in(["event", "username"], "Peer Assistant")
    |> put_in(["event", "app_id"], "A_OTHER_APP")
    |> put_in(["event", "bot_id"], "B_OTHER_BOT")
    |> put_in(["event", "text"], "我查完了，结论在下面")
    |> put_in(["event", "ts"], ts)
    |> put_in(["event", "event_ts"], ts)
    |> put_in(["event", "thread_ts"], thread_ts)
  end

  defp agent_mention_envelope(connect, event_id, ts) do
    connect
    |> root_envelope(event_id)
    |> put_in(["event", "user"], "U_OTHER_BOT")
    |> put_in(["event", "app_id"], "A_OTHER_APP")
    |> put_in(["event", "bot_id"], "B_OTHER_BOT")
    |> put_in(["event", "text"], "<@#{connect["bot_user_id"]}> 这个 PR 我看过了")
    |> put_in(["event", "ts"], ts)
    |> put_in(["event", "event_ts"], ts)
  end

  defp route_scope(connect, envelope) do
    event = envelope["event"]

    %{
      "tenant_id" => connect["tenant_id"],
      "group_id" => connect["group_id"],
      "connect_id" => connect["connect_id"],
      "connect_generation" => connect["connect_generation"],
      "workspace_id" => connect["workspace_id"],
      "channel_id" => event["channel"],
      "root_thread_ts" => event["thread_ts"] || event["ts"]
    }
  end

  defp projected_triage_thread!(connect) do
    authority = Map.put(connect, "connect_generation", ULID.generate())
    refute authority["connect_generation"] == connect["connect_generation"]
    root = root_envelope(connect, "Ev-projected-root")
    scope = route_scope(authority, root)

    assert {:ok, identity} =
             ThreadRouteOwner.clickhouse_root_claim_identity(scope, 1_787_019_000_000_001)

    assert {:ok, :triage} = ThreadRouteOwner.claim_triage(scope, identity)
    {root, scope, identity}
  end

  defp signed_headers(connect, envelope) do
    body = Jason.encode!(envelope)
    timestamp = SystemsClock.system_time(:second)

    mac =
      :crypto.mac(:hmac, :sha256, connect["signing_secret"], "v0:#{timestamp}:#{body}")
      |> Base.encode16(case: :lower)

    [
      {"x-slack-request-timestamp", Integer.to_string(timestamp)},
      {"x-slack-signature", "v0=" <> mac}
    ]
  end

  defp receipt_key(connect, envelope),
    do: Keys.ctl_im_slack_event_receipt(connect["connect_id"], envelope["event_id"])

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp use_legacy_channel_authority! do
    Repo.query!("""
    DELETE FROM salix_cutover_markers
    WHERE name IN ('slack_triage_channels_v1', 'slack_triage_channels_v1_preparing')
    """)
  end

  defp restore_projected_channel_authority! do
    Repo.query!("""
    INSERT INTO salix_cutover_markers (name, completed_at, evidence)
    VALUES ('slack_triage_channels_v1', now(), '{"mode":"callback-route-test"}'::jsonb)
    ON CONFLICT (name) DO NOTHING
    """)
  end
end
