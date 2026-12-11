defmodule SalixIM.SlackTriageCallbackRouteTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixIM.Provider.Slack.ThreadRouteOwner
  alias SalixIM.TestSupport.BanditServer
  alias SalixIM.{ProviderHTTP, SlackMessageMirror}
  alias SalixStore.{CasRecord, Ids, Keys, Repo, S3, TriageRecords, ULID}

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

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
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
      triage_backend: SystemsRuntime.get_env(:salix_store, :triage_record_backend),
      delivery: SystemsRuntime.get_env(:salix_im, :agent_delivery_mod),
      mirror: SystemsRuntime.get_env(:salix_im, :slack_message_mirror_mod),
      outbox: SystemsRuntime.get_env(:salix_im, :slack_message_mirror_outbox),
      slack_api: SystemsRuntime.get_env(:salix_im, :slack_api_base_url),
      test_pid: SystemsRuntime.get_env(:salix_im, :triage_route_test_pid)
    }

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    SystemsRuntime.put_env(:salix_store, :triage_record_backend, TriageRecords)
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
      restore_env(:salix_store, :triage_record_backend, previous.triage_backend)
      restore_env(:salix_im, :agent_delivery_mod, previous.delivery)
      restore_env(:salix_im, :slack_message_mirror_mod, previous.mirror)
      restore_env(:salix_im, :slack_message_mirror_outbox, previous.outbox)
      restore_env(:salix_im, :slack_api_base_url, previous.slack_api)
      restore_env(:salix_im, :triage_route_test_pid, previous.test_pid)
    end)

    {:ok, connect: connect}
  end

  # Neither an ambient root nor an agent's explicit mention may create Triage
  # authority or a receipt from the callback; both are mirrored for the CH patrol.
  for {name, envelope, ts} <- [
        {"an ambient callback is mirrored but cannot create Triage authority or a receipt",
         :ambient_root, "1787019000.000001"},
        {"an explicit agent mention is mirrored but waits for the CH patrol", :agent_mention,
         "1787019020.000001"}
      ] do
    @envelope envelope
    @ts ts
    test name, %{connect: connect} do
      envelope =
        case @envelope do
          :ambient_root -> root_envelope(connect, "Ev-ambient-observation-only")
          :agent_mention -> agent_mention_envelope(connect, "Ev-agent-directed", @ts)
        end

      assert callback(connect, envelope) == {:error, :ignored}
      settle_receive({:mirrored, %{"message_ts" => @ts}})
      assert ThreadRouteOwner.lookup(route_scope(connect, envelope)) == :unbound
      assert CasRecord.get(receipt_key(connect, envelope)) == {:error, :not_found}
      refute_received {:triage_consumer_called, _, _}
      refute_received {:explicit_mention_delivery, _, _, _}
    end
  end

  test "a human app mention remains an explicit command callback", %{connect: connect} do
    envelope = human_mention_envelope(connect, "Ev-human-command", "1787019010.000001")

    assert callback(connect, envelope) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, agent_id, _payload, _opts})
    assert agent_id == connect["inbound_agent_id"]
    assert ThreadRouteOwner.lookup(route_scope(connect, envelope)) == {:ok, :legacy}
    refute_received {:triage_consumer_called, _, _}
  end

  test "a tenant on Slack group triage keeps its commands; the older triage has no authority",
       %{connect: connect} do
    authority = fn ->
      SalixIM.ProviderConnects.get_slack_triage_authority(
        connect["tenant_id"],
        connect["group_id"],
        connect["connect_id"],
        connect["approved_channel_id"]
      )
    end

    assert {:ok, _authority} = authority.()
    on_group_slack_triage!(connect)
    assert authority.() == {:error, :slack_triage_authority_ineligible}

    # Taken off, the older triage answers for it again at once.
    :ok = SalixIM.GroupTriage.Slack.disable_tenant(connect["tenant_id"])
    assert {:ok, _authority} = authority.()
    :ok = SalixIM.GroupTriage.Slack.enable_tenant(connect["tenant_id"], copy: false)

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

  test "a tenant moved to Slack group triage keeps the channels it watched, on or paused", %{
    connect: connect
  } do
    restore_projected_channel_authority!()

    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
      DELETE FROM slack_group_triage_tenants;
    END $$;
    """)

    on_exit(fn -> Repo.query!("DELETE FROM slack_group_triage_tenants") end)

    for {channel, enabled} <- [{"C_HELP", true}, {"C_QUIET", false}] do
      attrs = %{
        "tenant_id" => connect["tenant_id"],
        "group_id" => connect["group_id"],
        "connect_id" => connect["connect_id"],
        "channel_id" => channel,
        "installation_generation" => connect["connect_generation"],
        "workspace_id" => connect["workspace_id"],
        "channel_name" => String.downcase(channel)
      }

      assert {:ok, _} = SalixStore.SlackTriageChannels.provision(attrs)

      assert :ok =
               SalixStore.SlackTriageChannels.set_enabled(
                 connect["tenant_id"],
                 connect["group_id"],
                 connect["connect_id"],
                 channel,
                 connect["connect_generation"],
                 enabled
               )
    end

    :ok = SalixIM.GroupTriage.Slack.enable_tenant(connect["tenant_id"], updated_by: "usr_ops")

    assert Repo.query!(
             "SELECT connect_id, router_agent_id, enabled FROM slack_group_triage_sources"
           ).rows == [[connect["connect_id"], connect["inbound_agent_id"], true]]

    assert Repo.query!(
             "SELECT chat_id, chat_name, enabled FROM slack_group_triage_chats ORDER BY chat_id"
           ).rows == [["C_HELP", "c_help", true], ["C_QUIET", "c_quiet", false]]

    assert {:ok, true} = SalixIM.GroupTriage.Slack.rollout_status(connect["tenant_id"])

    # Taken off and moved back: the same channels, on and paused as they were;
    # in between the older triage has its authority, and group triage takes
    # nothing in.
    channels = fn ->
      Repo.query!("SELECT chat_id, enabled FROM slack_group_triage_chats ORDER BY chat_id").rows
    end

    before = channels.()
    :ok = SalixIM.GroupTriage.Slack.disable_tenant(connect["tenant_id"])

    assert {:ok, _authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               connect["tenant_id"],
               connect["group_id"],
               connect["connect_id"],
               "C_HELP"
             )

    ambient =
      root_envelope(connect, "Ev-gt-off")
      |> put_in(["event", "channel"], "C_HELP")
      |> put_in(["event", "ts"], "1787019070.000001")
      |> put_in(["event", "event_ts"], "1787019070.000001")

    assert {:error, :ignored} = callback(connect, ambient)
    refute_received {:explicit_mention_delivery, _, _, _}
    assert Repo.query!("SELECT count(*)::int FROM slack_group_triage_batches").rows == [[0]]

    :ok = SalixIM.GroupTriage.Slack.enable_tenant(connect["tenant_id"])
    assert channels.() == before
    assert before == [["C_HELP", true], ["C_QUIET", false]]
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

  test "a projected Triage subscription admits a peer without Router participation", %{
    connect: connect
  } do
    {root, scope, identity} = projected_triage_thread!(connect)
    subscription_scope = Map.put(scope, "agent_id", connect["inbound_agent_id"])

    assert {:ok, _} =
             SalixStore.SlackTriageThreadSubscriptions.activate(subscription_scope, %{
               "obligation_id" => "triage-product-" <> String.duplicate("a", 64),
               "provider_message_ref" => "slack:1787019001.000001"
             })

    reply =
      bot_reply_envelope(connect, "Ev-subscribed-peer", "1787019002.000001", root["event"]["ts"])

    assert callback(connect, reply) == {:ok, :accepted}
    settle_receive({:explicit_mention_delivery, _, _, _})
    assert ThreadRouteOwner.verify_claim(scope, :triage, identity) == {:ok, :triage}

    # Channel admission revocation cannot reuse the old subscription. This
    # unmentioned input did not establish a separate human command lane.
    assert :ok =
             SalixStore.SlackTriageChannels.set_enabled(
               connect["tenant_id"],
               connect["group_id"],
               connect["connect_id"],
               connect["approved_channel_id"],
               connect["connect_generation"],
               false
             )

    later =
      reply
      |> Map.put("event_id", "Ev-disabled-channel-peer")
      |> put_in(["event", "ts"], "1787019003.000001")

    assert callback(connect, later) == {:error, :ignored}
    refute_received {:explicit_mention_delivery, _, _, _}
  end

  # The older Slack triage knows no probation or pause: an AI colleague's
  # Group (`operator`) has no authority there, so it neither takes in nor
  # answers anything, and what it took in before no longer holds.
  test "an AI colleague's Group gets nothing from the older Slack triage", %{connect: connect} do
    assert {:ok, earlier} = older_authority(connect)
    mark_operator!(connect)

    assert older_authority(connect) == {:error, :slack_triage_authority_ineligible}

    assert SalixIM.ProviderConnects.verify_slack_triage_authority(earlier) ==
             {:error, :slack_triage_authority_stale}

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
    {root, scope, _identity} = projected_triage_thread!(connect)

    assert {:ok, _} =
             SalixStore.SlackTriageThreadSubscriptions.activate(
               Map.put(scope, "agent_id", connect["inbound_agent_id"]),
               %{
                 "obligation_id" => "triage-product-" <> String.duplicate("c", 64),
                 "provider_message_ref" => "slack:1787019001.000001"
               }
             )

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
    settle_receive({:explicit_mention_delivery, _, _payload, _opts})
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
      DELETE FROM slack_group_triage_tenants;
    END $$;
    """)

    :ok = SalixIM.GroupTriage.Slack.enable_tenant(connect["tenant_id"], copy: false)
    on_exit(fn -> Repo.query!("DELETE FROM slack_group_triage_tenants") end)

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
    restore_projected_channel_authority!()

    assert {:ok, _} =
             SalixStore.SlackTriageChannels.provision(%{
               "tenant_id" => connect["tenant_id"],
               "group_id" => connect["group_id"],
               "connect_id" => connect["connect_id"],
               "channel_id" => connect["approved_channel_id"],
               "installation_generation" => connect["connect_generation"],
               "workspace_id" => connect["workspace_id"],
               "channel_name" => "test-channel"
             })

    assert {:ok, authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               connect["tenant_id"],
               connect["group_id"],
               connect["connect_id"],
               connect["approved_channel_id"]
             )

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

  defp provision_channels!(connect, channels) do
    restore_projected_channel_authority!()

    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
      DELETE FROM slack_group_triage_tenants;
    END $$;
    """)

    on_exit(fn -> Repo.query!("DELETE FROM slack_group_triage_tenants") end)

    for {channel, enabled} <- channels do
      assert {:ok, _} =
               SalixStore.SlackTriageChannels.provision(%{
                 "tenant_id" => connect["tenant_id"],
                 "group_id" => connect["group_id"],
                 "connect_id" => connect["connect_id"],
                 "channel_id" => channel,
                 "installation_generation" => connect["connect_generation"],
                 "workspace_id" => connect["workspace_id"],
                 "channel_name" => String.downcase(channel)
               })

      assert :ok =
               SalixStore.SlackTriageChannels.set_enabled(
                 connect["tenant_id"],
                 connect["group_id"],
                 connect["connect_id"],
                 channel,
                 connect["connect_generation"],
                 enabled
               )
    end
  end

  defp moved_chats(tenant),
    do:
      Repo.query!(
        "SELECT count(*)::int FROM slack_group_triage_chats WHERE tenant_id = $1",
        [tenant]
      ).rows

  test "a tenant whose channel list cannot be read whole is not moved", %{connect: connect} do
    provision_channels!(connect, Enum.map(1..201, &{"C#{&1}", true}))
    tenant = connect["tenant_id"]

    assert {:ok, %{channels: page, scan_complete: false}} =
             SalixIM.ProviderConnects.list_configured_slack_triage_channels(
               tenant,
               connect["group_id"],
               connect["connect_id"]
             )

    assert length(page) == 200

    assert {:error, :incomplete_channel_scan} = SalixIM.GroupTriage.Slack.enable_tenant(tenant)
    assert {:ok, false} = SalixIM.GroupTriage.Slack.rollout_status(tenant)
    assert moved_chats(tenant) == [[0]]
  end

  test "a tenant whose Group cannot be read now is not moved", %{connect: connect} do
    provision_channels!(connect, [{"C_HELP", true}, {"C_QUIET", false}])
    tenant = connect["tenant_id"]
    :ok = S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_group(connect["group_id"])})

    assert {:error, _reason} = SalixIM.GroupTriage.Slack.enable_tenant(tenant)
    :ok = S3.Fake.reset()
    assert {:ok, false} = SalixIM.GroupTriage.Slack.rollout_status(tenant)
    assert moved_chats(tenant) == [[0]]
  end

  defp older_authority(connect),
    do:
      SalixIM.ProviderConnects.get_slack_triage_authority(
        connect["tenant_id"],
        connect["group_id"],
        connect["connect_id"],
        connect["approved_channel_id"]
      )

  defp rollout_and_moved(tenant) do
    {:ok, on?} = SalixIM.GroupTriage.Slack.rollout_status(tenant)
    [[moved]] = moved_chats(tenant)
    {on?, moved}
  end

  test "a Group named for the move brings its connect's channel when it reads", %{
    connect: connect
  } do
    tenant = connect["tenant_id"]
    on_exit(fn -> Repo.query!("DELETE FROM slack_group_triage_tenants") end)
    assert {:ok, _authority} = older_authority(connect)
    assert {:ok, []} = SalixStore.SlackGroupTriage.older_triage_connects(tenant)

    assert :ok = SalixIM.GroupTriage.Slack.enable_tenant(tenant, groups: [connect["group_id"]])
    assert {true, 1} = rollout_and_moved(tenant)
  end

  test "a Group named for the move that cannot be read now leaves the older triage serving", %{
    connect: connect
  } do
    tenant = connect["tenant_id"]
    assert {:ok, _authority} = older_authority(connect)
    assert {:ok, []} = SalixStore.SlackGroupTriage.older_triage_connects(tenant)

    # A one-shot fault; the reset after the test clears it if it was not read.
    on_exit(fn -> S3.Fake.reset() end)
    :ok = S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_group(connect["group_id"])})
    outcome = SalixIM.GroupTriage.Slack.enable_tenant(tenant, groups: [connect["group_id"]])

    assert {:error, _reason} = outcome
    assert {false, 0} = rollout_and_moved(tenant)
    assert {:ok, _authority} = older_authority(connect)
  end

  # The release task an operator runs (`SalixIM.Release.slack_group_triage/3`).
  defp release(tenant, action, opts \\ []),
    do:
      SalixIM.Release.slack_group_triage(
        tenant,
        action,
        [ensure_started: fn _app -> {:ok, []} end] ++ opts
      )

  test "the release task's dry runs show the move and write nothing", %{connect: connect} do
    provision_channels!(connect, [{"C_HELP", true}, {"C_QUIET", false}])
    tenant = connect["tenant_id"]
    connect_id = connect["connect_id"]

    assert %{
             slack_group_triage: false,
             copies_sources: [%{connect_id: ^connect_id, enabled: true, ai_colleague: false}],
             copies_chats: chats
           } = release(tenant, :enable)

    assert chats |> Enum.map(&{&1.chat_id, &1.enabled}) |> Enum.sort() ==
             [{"C_HELP", true}, {"C_QUIET", false}]

    assert %{slack_group_triage: false, sources: [], ai_colleague_sources: 0} =
             release(tenant, :disable)

    assert rollout_and_moved(tenant) == {false, 0}
    assert Repo.query!("SELECT count(*)::int FROM slack_group_triage_sources").rows == [[0]]
  end

  test "the release task moves a tenant on with its channels, and off naming its AI colleagues",
       %{connect: connect} do
    provision_channels!(connect, [{"C_HELP", true}, {"C_QUIET", false}])
    tenant = connect["tenant_id"]

    assert %{
             slack_group_triage: true,
             sources: [%{enabled: true, chats_enabled: 1, chats: 2, ai_colleague: false}],
             unsettled_batches: 0
           } = release(tenant, :enable, apply: true, updated_by: "ops")

    mark_operator!(connect)

    {:ok, :appended, _batch_id} =
      SalixStore.SlackGroupTriage.append_ambient_message(
        %{
          tenant_id: tenant,
          provider: "slack",
          group_id: connect["group_id"],
          connect_id: connect["connect_id"],
          router_agent_id: connect["inbound_agent_id"],
          chat_id: "C_HELP",
          chat_name: "help",
          thread_key: ""
        },
        %{
          message_id: "1787019100.000001",
          sender_id: "U1",
          text: "is the deploy done?",
          sent_at_ms: 1_787_019_100_000
        }
      )

    assert %{
             slack_group_triage: true,
             unsettled_batches: 1,
             ai_colleague_sources: 1,
             sources: [%{ai_colleague: true}]
           } = release(tenant, :disable)

    assert %{slack_group_triage: true} = release(tenant, :status)

    assert %{slack_group_triage: false, unsettled_batches: 0} =
             release(tenant, :disable, apply: true)
  end

  test "the release task raises on a read it cannot make and moves nothing", %{connect: connect} do
    provision_channels!(connect, [{"C_HELP", true}])
    tenant = connect["tenant_id"]

    # A one-shot fault; the reset after the test clears it if it was not read.
    on_exit(fn -> S3.Fake.reset() end)
    :ok = S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_group(connect["group_id"])})

    assert_raise RuntimeError, ~r/refused/, fn ->
      release(tenant, :enable, apply: true, updated_by: "ops")
    end

    assert rollout_and_moved(tenant) == {false, 0}
  end

  test "the release task distinguishes a post-commit status read failure from a pre-switch refusal",
       %{connect: connect} do
    provision_channels!(connect, [{"C_HELP", true}])
    tenant = connect["tenant_id"]
    on_exit(fn -> S3.Fake.reset() end)

    assert %{slack_group_triage: true} = release(tenant, :enable, apply: true, updated_by: "ops")

    # Disable commits in Postgres without reading S3; the 503 fires only on the
    # post-commit status read of the Group.
    :ok = S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_group(connect["group_id"])})

    disable_error =
      assert_raise RuntimeError,
                   ~r/disable already committed.*post-commit status read failed/,
                   fn ->
                     release(tenant, :disable, apply: true)
                   end

    refute disable_error.message =~ "refused"
    assert SalixIM.GroupTriage.Slack.rollout_status(tenant) == {:ok, false}

    # Re-enable with no older channels to copy: enable commits in Postgres and
    # the 503 fires only on the post-commit status read of the retained source.
    Repo.query!("DELETE FROM slack_triage_channels WHERE tenant_id = $1", [tenant])
    :ok = S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_group(connect["group_id"])})

    enable_error =
      assert_raise RuntimeError,
                   ~r/enable already committed.*post-commit status read failed/,
                   fn ->
                     release(tenant, :enable, apply: true, updated_by: "ops")
                   end

    refute enable_error.message =~ "refused"
    assert SalixIM.GroupTriage.Slack.rollout_status(tenant) == {:ok, true}
  end

  test "the release task refuses wildcard and empty tenants on preview and status" do
    for tenant <- ["*", ""], action <- [:status, :enable, :disable] do
      assert_raise RuntimeError, ~r/invalid_tenant/, fn ->
        release(tenant, action)
      end
    end
  end
end
