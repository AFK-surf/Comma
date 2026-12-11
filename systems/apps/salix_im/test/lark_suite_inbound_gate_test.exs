defmodule SalixIM.LarkSuiteInboundGateTest do
  @moduledoc """
  Admission of Feishu and Lark callbacks by the Group's `project_kind` and
  inbound whitelist (`SalixIM.LarkSuiteInboundGate`), on the request URL and
  the long connection of both providers.

  A connect of a `"cxo"` Group (locked whatever its record holds), or of a
  Group whose whitelist is on, takes a person's private message, card press,
  bot menu tap, meeting invitation or chat join only from a listed person:
  anyone else's is answered as ignored and leaves nothing behind (no mirror
  row, no triage, no Router input, no welcome, no meeting). Anyone else's
  group message is kept in the mirror, and ambient talk goes to triage, but
  it never reaches the Router. Events that name no person pass. A
  `"standard"` Group without the whitelist, and a Group from before
  `project_kind`, take every event as before. A `"privacy"` Group's routing
  is tested in `SalixIM.PrivacyCftRouterTest`.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{Conversations, LarkInbound, ProviderHTTP, RouterConversationInput}
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Ids, Keys, Repo}
  alias SalixStore.GroupTriage, as: TriageStore

  @bot "ou_bot_self"
  @human "ou_alice"
  @lead "ou_lead"
  @chat "oc_gate_group"
  @token "verification-token"

  defmodule API do
    @moduledoc "Feishu's and Lark's OpenAPI: every call is reported to the test."
    import Plug.Conn

    def init(test_pid), do: test_pid

    def call(conn, test_pid) do
      {:ok, raw, conn} = read_body(conn)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)
      ["open-apis" | path] = conn.path_info
      SystemsRuntime.Proc.send(test_pid, {:open_api, conn.method, path, body})

      data =
        case path do
          ["auth", "v3", "tenant_access_token", "internal"] ->
            %{"code" => 0, "tenant_access_token" => "t", "expire" => 7200}

          _other ->
            %{"code" => 0, "msg" => "ok", "data" => %{"message_id" => "om_sent"}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(data))
    end
  end

  defmodule Capture do
    @moduledoc "Mirror outboxes and the meeting bot: each call is reported to the test."

    def append(row, kind), do: report({:mirror, kind, row})
    def record_batch(_rows), do: :ok

    def handle_event(_connect, envelope) do
      report({:meeting, envelope})
      {:ok, :handled}
    end

    defp report(message) do
      SystemsRuntime.Proc.send(SystemsRuntime.get_env(:salix_im, :gate_test_pid), message)
      :ok
    end
  end

  defmodule AppStore do
    @moduledoc "The Feishu app whose verification token signs the request URL callbacks."
    def get_feishu_tenant_app(_tenant_id, _app_id),
      do: {:ok, %{"app_id" => "", "verification_token" => "verification-token"}}
  end

  setup ctx do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    prev_api = {
      SystemsRuntime.get_env(:salix_im, :feishu_api_base_url),
      SystemsRuntime.get_env(:salix_im, :lark_api_base_url),
      SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    }

    api_base = BanditServer.serve_plug!(API, SystemsRuntime.Proc.self()) <> "/open-apis"
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, api_base)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, api_base)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.NoopAgentDelivery)
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    for {key, value} <- [
          gate_test_pid: SystemsRuntime.Proc.self(),
          feishu_message_mirror_mod: Capture,
          feishu_message_mirror_outbox: Capture,
          lark_message_record_mod: Capture,
          lark_message_record_outbox: Capture,
          lark_meeting_bot_mod: Capture,
          provider_app_store_mod: AppStore
        ],
        do: SystemsRuntime.Test.put_env(:salix_im, key, value)

    Repo.query!(
      "WITH _b AS (DELETE FROM lark_suite_triage_batches), _c AS (DELETE FROM lark_suite_triage_chats) DELETE FROM lark_suite_triage_sources"
    )

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)

      for {key, value} <-
            Enum.zip(
              [:feishu_api_base_url, :lark_api_base_url, :agent_delivery_mod],
              Tuple.to_list(prev_api)
            ) do
        if value,
          do: SystemsRuntime.put_env(:salix_im, key, value),
          else: SystemsRuntime.delete_env(:salix_im, key)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router",
        group_id: group_id
      })

    SalixAgent.TestSupport.create_control_group!(
      group_id,
      %{
        "router_agent_id" => router["agent_id"],
        "billing_owner" => %{"salix_tenant_id" => tenant_id}
      }
      |> then(&if(ctx.kind, do: Map.put(&1, "project_kind", ctx.kind), else: &1))
    )

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    provider = ctx.provider

    connect = %{
      "provider" => provider,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => "con_#{provider}_#{suffix}",
      "app_id" => "cli_#{provider}_#{suffix}",
      "app_name" => "SelfBot",
      "app_secret" => "secret",
      "verification_token" => @token,
      "bot_open_id" => @bot,
      "events" => "socket",
      "status" => "connected",
      "created_at" => 1,
      "updated_at" => 1
    }

    {:ok, _created} =
      CasRecord.create(Keys.ctl_im_connect(group_id, connect["connect_id"]), connect)

    {:ok, _source} =
      TriageStore.upsert_source(%{
        tenant_id: tenant_id,
        provider: provider,
        connect_id: connect["connect_id"],
        group_id: group_id,
        router_agent_id: router["agent_id"],
        enabled: true
      })

    {:ok, _chat} =
      TriageStore.add_or_enable_chat(%{
        tenant_id: tenant_id,
        provider: provider,
        connect_id: connect["connect_id"],
        group_id: group_id,
        chat_id: @chat,
        chat_name: "Gate Group"
      })

    whitelist = ctx[:whitelist]

    if whitelist do
      key = "provider_user|#{connect["connect_id"]}|#{@human}"
      list = fn names -> if(whitelist[:listed] in names, do: [key], else: []) end

      SalixAgent.TestSupport.create_control_group!(
        group_id,
        %{"lead_principals" => list.([:lead])}
        |> then(fn attrs ->
          case whitelist[:restricted] do
            nil ->
              attrs

            restricted ->
              Map.put(attrs, "inbound_whitelist", %{
                "restricted" => restricted,
                "members" => list.([:member])
              })
          end
        end)
      )
    end

    # Strict Swarm governance (`SalixAgent.SwarmGovernance`): the Group's one
    # lead is the sender (@human) or somebody else.
    case ctx[:governance] do
      nil ->
        :ok

      who ->
        lead = if who == :sender, do: @human, else: @lead

        SalixAgent.TestSupport.create_control_group!(group_id, %{
          "strict_governance" => true,
          "lead_principals" => ["provider_user|#{connect["connect_id"]}|#{lead}"]
        })
    end

    %{group_id: group_id, connect: connect}
  end

  # ---- the six kinds of event ----

  defp header(event_id, event_type),
    do: %{
      "event_id" => event_id,
      "event_type" => event_type,
      "tenant_key" => "tk_gate",
      "token" => @token
    }

  defp message(message_id, opts) do
    %{
      "schema" => "2.0",
      "header" => header("ev_" <> message_id, "im.message.receive_v1"),
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => @human}, "sender_type" => "user"},
        "message" => %{
          "message_id" => message_id,
          "chat_id" => Keyword.get(opts, :chat_id, @chat),
          "chat_type" => Keyword.get(opts, :chat_type, "group"),
          "message_type" => "text",
          "create_time" => "1795080000000",
          "content" => Jason.encode!(%{"text" => Keyword.get(opts, :text, "hello")}),
          "mentions" => Keyword.get(opts, :mentions, [])
        }
      }
    }
  end

  defp p2p(message_id), do: message(message_id, chat_id: "oc_p2p_gate", chat_type: "p2p")

  defp mention(message_id),
    do:
      message(message_id,
        text: "@_user_1 help",
        mentions: [%{"key" => "@_user_1", "id" => %{"open_id" => @bot}, "name" => "SelfBot"}]
      )

  defp ambient(message_id), do: message(message_id, text: "just chatting")

  defp card(card_message_id),
    do: %{
      "schema" => "2.0",
      "header" => header("ev_" <> card_message_id, "card.action.trigger"),
      "event" => %{
        "operator" => %{"open_id" => @human},
        "action" => %{
          "tag" => "button",
          "value" => %{"bft_question" => true, "text" => "Ship it?"},
          "form_value" => %{"bft_question_answer" => "yes"}
        },
        "context" => %{"open_message_id" => card_message_id, "open_chat_id" => @chat}
      }
    }

  defp menu(event_id),
    do: %{
      "schema" => "2.0",
      "header" => header(event_id, "application.bot.menu_v6"),
      "event" => %{
        "event_key" => "summarize_today",
        "operator" => %{"operator_id" => %{"open_id" => @human}}
      }
    }

  defp meeting(event_id),
    do: %{
      "schema" => "2.0",
      "header" => header(event_id, "vc.bot.meeting_invited_v1"),
      "event" => %{
        "inviter" => %{"id" => %{"open_id" => @human}},
        "meeting" => %{"id" => "6911188411934433028"}
      }
    }

  defp meeting_ended(event_id),
    do: %{
      "schema" => "2.0",
      "header" => header(event_id, "vc.bot.meeting_ended_v1"),
      "event" => %{"meeting" => %{"id" => "6911188411934433028"}}
    }

  defp chat_join(event_id, operator \\ @human),
    do: %{
      "schema" => "2.0",
      "header" => header(event_id, "im.chat.member.bot.added_v1"),
      "event" => %{
        "chat_id" => @chat,
        "name" => "Gate Group",
        "operator_id" => %{"open_id" => operator}
      }
    }

  # The same envelope under an event type the gate has no category for.
  defp retyped(env), do: put_in(env, ["header", "event_type"], "im.message.custom_v1")

  defp challenge, do: %{"type" => "url_verification", "challenge" => "c-123", "token" => @token}

  # A message event dressed as a URL check with an empty challenge.
  defp disguised(message_id),
    do:
      mention(message_id)
      |> Map.merge(%{"type" => "url_verification", "challenge" => "", "token" => @token})

  defp recall(message_id),
    do: %{
      "schema" => "2.0",
      "header" => header("ev_recall_" <> message_id, "im.message.recalled_v1"),
      "event" => %{
        "message_id" => message_id,
        "chat_id" => @chat,
        "recall_time" => "1795080001000",
        "recall_type" => "message_owner"
      }
    }

  defp bot_left(event_id),
    do: %{
      "schema" => "2.0",
      "header" =>
        header(event_id, "im.chat.member.bot.deleted_v1")
        |> Map.put("create_time", "1795080002000"),
      "event" => %{"chat_id" => @chat, "operator_id" => %{"open_id" => @human}}
    }

  # ---- the two ways each provider hears an event ----

  defp socket("feishu", connect, env), do: ProviderHTTP.handle_feishu_socket_event(connect, env)
  defp socket("lark", connect, env), do: LarkInbound.handle_socket_event(connect, env)

  defp request_url("feishu", connect, env) do
    raw = Jason.encode!(env)

    connect
    |> Map.put("events", "webhook")
    |> ProviderHTTP.handle_feishu_event(env, [], raw)
  end

  defp request_url("lark", connect, env) do
    raw = Jason.encode!(env)
    LarkInbound.handle_event(Map.put(connect, "events", "webhook"), env, [], raw)
  end

  # ---- what an event left behind ----

  defp router_input?(group_id, source_id) do
    {:ok, conversation} = RouterConversationInput.ensure(group_id)

    {:ok, messages} =
      Conversations.list_group_conversation_messages(
        group_id,
        conversation["conversation_id"],
        limit: 100
      )

    Enum.any?(
      messages,
      &(get_in(&1, ["agent_input", :trusted_origin, "source_message_id"]) == source_id)
    )
  end

  defp source(connect, suffix),
    do: "im_provider:#{connect["provider"]}:#{connect["connect_id"]}:#{suffix}"

  defp triaged?(message_id) do
    Repo.query!("SELECT message_ids FROM lark_suite_triage_batches").rows
    |> List.flatten()
    |> List.flatten()
    |> Enum.member?(message_id)
  end

  defp ignored_answer?(provider, answer, reason \\ :not_in_inbound_whitelist)

  defp ignored_answer?("feishu", {:ok, %{ignored: true, ignored_reason: reason}}, expected),
    do: reason == Atom.to_string(expected)

  defp ignored_answer?("feishu", {:error, {:ignored, reason}}, expected), do: reason == expected
  defp ignored_answer?("lark", {:ok, %{"ok" => true} = ack}, _reason), do: map_size(ack) == 1
  defp ignored_answer?(_provider, _answer, _reason), do: false

  # Whitelists that leave the sender (@human) out: a `"cxo"` Group whose
  # record has no whitelist at all (fail-closed), a `"cxo"` Group whose
  # sender is only a lead (a `"cxo"` Group admits its members alone), and a
  # `"standard"` Group whose whitelist is on with nobody in it.
  for provider <- ~w(feishu lark),
      {kind, whitelist} <- [
        {"cxo", nil},
        {"cxo", %{restricted: true, listed: :lead}},
        {"standard", %{restricted: true, listed: :nobody}}
      ] do
    @tag provider: provider, kind: kind, whitelist: whitelist
    test "#{provider} #{kind} #{inspect(whitelist)}: an outsider never reaches the Router", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      denied = [
        {:p2p, p2p("om_p2p")},
        {:card, card("om_card")},
        {:menu, menu("ev_menu")},
        {:meeting, meeting("ev_meeting")},
        # A private message under another event type is still a message.
        {:p2p_retyped, retyped(p2p("om_p2p_retyped"))}
      ]

      for {name, env} <- denied, deliver <- [&socket/3, &request_url/3] do
        answer = deliver.(provider, connect, env)
        assert ignored_answer?(provider, answer), "#{name}: #{inspect(answer)}"
      end

      # Nothing of a denied event is kept.
      refute_received {:mirror, _kind, _row}
      refute_received {:meeting, _envelope}

      # A message outside a private chat (a topic group too) is kept in the
      # mirror only: it goes to no triage, which could answer in the chat or
      # wake the Router, and never reaches the Router. One under another
      # event type is judged the same; the mirror keeps message events only.
      for {id, env, mirrored?} <- [
            {"om_mention", mention("om_mention"), true},
            {"om_ambient", ambient("om_ambient"), true},
            {"om_topic", message("om_topic", chat_type: "topic_group", text: "topic"), true},
            {"om_retyped", retyped(ambient("om_retyped")), false}
          ],
          deliver <- [&socket/3, &request_url/3] do
        assert {:observe_only, :not_in_inbound_whitelist} =
                 SalixIM.LarkSuiteInboundGate.admit(provider, connect, env)

        assert ignored_answer?(provider, deliver.(provider, connect, env)), id

        if mirrored?,
          do: assert_received({:mirror, "message", _row}),
          else: refute_received({:mirror, _, _})

        refute triaged?(id), id
      end

      # The bot added to a chat by an outsider: its presence is recorded,
      # with no welcome and nothing for the Router.
      assert {:observe_only, :not_in_inbound_whitelist} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, chat_join("ev_join"))

      for deliver <- [&socket/3, &request_url/3],
          do: assert(ignored_answer?(provider, deliver.(provider, connect, chat_join("ev_join"))))

      # A message dressed as a URL check is no URL check, and no way in.
      _answer = request_url(provider, connect, disguised("om_disguised"))
      refute router_input?(group_id, source(connect, "om_disguised"))

      for id <- ~w(om_p2p om_p2p_retyped om_mention om_ambient om_topic om_retyped om_card),
          do: refute(router_input?(group_id, source(connect, id)), id)

      refute router_input?(group_id, source(connect, "menu:ev_menu"))
      refute router_input?(group_id, source(connect, "channel_joined:#{@chat}:ev_join"))
      refute_received {:open_api, "POST", ["im", "v1", "messages" | _], _body}

      # Events that name no person pass: a recall, the bot leaving, a meeting
      # that ended.
      for env <- [recall("om_p2p"), bot_left("ev_left"), meeting_ended("ev_ended")],
          do: assert(:allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, env))

      assert {:ok, _} = socket(provider, connect, recall("om_ambient"))
      assert_received {:mirror, "message", _row}
      assert {:ok, _} = socket(provider, connect, meeting_ended("ev_ended"))
      assert_received {:meeting, %{"header" => %{"event_id" => "ev_ended"}}}

      # The app can still be set up: the URL check carries no content.
      assert {:ok, %{"challenge" => "c-123"}} = request_url(provider, connect, challenge())
    end
  end

  # A listed sender: a `"cxo"` Group's member, and a `"standard"` Group's
  # lead while its whitelist is on with no member.
  for provider <- ~w(feishu lark),
      {kind, whitelist} <- [
        {"cxo", %{restricted: true, listed: :member}},
        {"standard", %{restricted: true, listed: :lead}}
      ] do
    @tag provider: provider, kind: kind, whitelist: whitelist
    test "#{provider} #{kind} #{inspect(whitelist)}: a listed person is admitted", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, p2p("om_p2p"))
      assert router_input?(group_id, source(connect, "om_p2p"))
      assert_received {:mirror, "message", _row}

      assert {:ok, _} = request_url(provider, connect, mention("om_mention"))
      assert router_input?(group_id, source(connect, "om_mention"))

      assert {:ok, _} = socket(provider, connect, card("om_card"))
      assert router_input?(group_id, source(connect, "om_card"))

      assert {:ok, _} = socket(provider, connect, menu("ev_menu"))
      assert router_input?(group_id, source(connect, "menu:ev_menu"))

      assert {:ok, _} = socket(provider, connect, meeting("ev_meeting"))
      assert_received {:meeting, %{"header" => %{"event_id" => "ev_meeting"}}}

      assert {:ok, _} = socket(provider, connect, chat_join("ev_join"))
      assert router_input?(group_id, source(connect, "channel_joined:#{@chat}:ev_join"))
    end
  end

  # The whitelist names provider users of one connect: the same open_id on
  # another connect of the Group is somebody else.
  for provider <- ~w(feishu lark) do
    @tag provider: provider, kind: "cxo", whitelist: %{restricted: true, listed: :member}
    test "#{provider}: a member key of another connect admits nothing here", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      other = Map.put(connect, "connect_id", connect["connect_id"] <> "_other")

      assert {:deny, :not_in_inbound_whitelist} =
               SalixIM.LarkSuiteInboundGate.admit(provider, other, p2p("om_p2p"))

      assert :allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, p2p("om_p2p"))
      refute router_input?(group_id, source(other, "om_p2p"))
    end
  end

  # A Group from before the whitelist, and one whose whitelist is off (its
  # list kept), take every event as before.
  for provider <- ~w(feishu lark),
      {kind, whitelist} <- [
        {nil, nil},
        {"standard", nil},
        {"standard", %{restricted: false, listed: :nobody}}
      ] do
    @tag provider: provider, kind: kind, whitelist: whitelist
    test "#{provider} #{kind || "no project_kind"} #{inspect(whitelist)}: every event is admitted as before",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, p2p("om_p2p"))
      assert router_input?(group_id, source(connect, "om_p2p"))
      assert_received {:mirror, "message", _row}

      assert {:ok, _} = request_url(provider, connect, mention("om_mention"))
      assert router_input?(group_id, source(connect, "om_mention"))

      assert {:ok, _} = socket(provider, connect, ambient("om_ambient"))
      assert triaged?("om_ambient")

      assert {:ok, _} = socket(provider, connect, card("om_card"))
      assert router_input?(group_id, source(connect, "om_card"))

      assert {:ok, _} = socket(provider, connect, menu("ev_menu"))
      assert router_input?(group_id, source(connect, "menu:ev_menu"))

      assert {:ok, _} = socket(provider, connect, meeting("ev_meeting"))
      assert_received {:meeting, %{"header" => %{"event_id" => "ev_meeting"}}}

      assert {:ok, _} = socket(provider, connect, chat_join("ev_join"))
      assert router_input?(group_id, source(connect, "channel_joined:#{@chat}:ev_join"))

      # The mirror keeps recalls the Router ignores.
      assert {:ok, _} = socket(provider, connect, recall("om_p2p"))
      assert_received {:mirror, "message", _row}

      for env <- [recall("om_p2p"), bot_left("ev_left")],
          do: assert(:allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, env))

      # A message dressed as a URL check gets the answer it got before: Lark
      # handles it as the message it is, Feishu refuses the malformed check.
      case provider do
        "lark" ->
          assert {:ok, _} = request_url(provider, connect, disguised("om_disguised"))
          assert router_input?(group_id, source(connect, "om_disguised"))

        "feishu" ->
          assert {:error, :invalid_envelope} =
                   request_url(provider, connect, disguised("om_disguised"))
      end
    end
  end

  # Under strict Swarm governance (`SalixIM.SwarmGovernance`) only the lead's
  # adding the bot asks the Router for a welcome. Anyone else's blocks the
  # chat: no welcome, and nothing written there reaches triage or the Router,
  # whoever writes it, until the lead adds the bot again; the lead hears of
  # it in a private message. This holds with the inbound whitelist on too.
  for provider <- ~w(feishu lark),
      whitelist <- [nil, %{restricted: true, listed: :nobody}] do
    @tag provider: provider, kind: "standard", governance: :somebody_else, whitelist: whitelist
    test "#{provider} #{inspect(whitelist)}: a non-lead adding the bot blocks the chat and the lead is told",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      for deliver <- [&socket/3, &request_url/3] do
        answer = deliver.(provider, connect, chat_join("ev_join"))
        assert ignored_answer?(provider, answer, :not_swarm_lead), inspect(answer)

        assert_received {:open_api, "POST", ["im", "v1", "messages"],
                         %{
                           "receive_id" => @lead,
                           "msg_type" => "text",
                           "uuid" => "gov-join-" <> _
                         }}
      end

      refute router_input?(group_id, source(connect, "channel_joined:#{@chat}:ev_join"))

      # Nothing of the blocked chat is kept, triaged or delivered: a message
      # of any chat type, a card press.
      untyped = put_in(mention("om_untyped"), ["event", "message", "chat_type"], "")

      for {id, env} <- [
            {"om_mention", mention("om_mention")},
            {"om_ambient", ambient("om_ambient")},
            {"om_untyped", untyped},
            {"om_card", card("om_card")}
          ],
          deliver <- [&socket/3, &request_url/3] do
        assert {:deny, :chat_not_authorized} =
                 SalixIM.LarkSuiteInboundGate.admit(provider, connect, env)

        assert ignored_answer?(provider, deliver.(provider, connect, env), :chat_not_authorized)
        refute router_input?(group_id, source(connect, id)), id
        refute triaged?(id), id
      end

      refute_received {:mirror, _kind, _row}

      # The bot leaving the chat still passes.
      assert :allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, bot_left("ev_left"))

      refute_received {:open_api, "POST", ["im", "v1", "messages"], _body}

      # The lead adds the bot again: welcome, and the chat is heard again.
      assert {:ok, _} = socket(provider, connect, chat_join("ev_rejoin", @lead))
      assert router_input?(group_id, source(connect, "channel_joined:#{@chat}:ev_rejoin"))

      if ctx[:whitelist] == nil do
        assert :allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, mention("om_after"))
        assert {:ok, _} = socket(provider, connect, mention("om_after"))
        assert router_input?(group_id, source(connect, "om_after"))
      end
    end
  end

  for provider <- ~w(feishu lark) do
    @tag provider: provider, kind: "standard", governance: :sender
    test "#{provider}: the lead adding the bot gets the welcome", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, chat_join("ev_join"))
      assert router_input?(group_id, source(connect, "channel_joined:#{@chat}:ev_join"))
      refute_received {:open_api, "POST", ["im", "v1", "messages"], _body}
    end

    # The bot joins or makes a chat on its own only for a lead's turn.
    @tag provider: provider, kind: "standard", governance: :somebody_else
    test "#{provider}: only a lead's turn has the bot join or make a chat", ctx do
      %{connect: connect} = ctx
      provider = connect["provider"]
      module = if provider == "feishu", do: SalixIM.Provider.Feishu, else: SalixIM.Provider.Lark

      as = fn open_id, fun ->
        origin = %{
          "provider" => provider,
          "principal_ref" => %{"connect_id" => connect["connect_id"], "subject_id" => open_id}
        }

        Process.put(:salix_im_provider_tool_context, %{
          "acting" => SalixStore.ActingPerson.encode({:person, origin, nil})
        })

        try do
          fun.()
        after
          Process.delete(:salix_im_provider_tool_context)
        end
      end

      for api <- ["#{provider}.join_chat", "#{provider}.create_chat"],
          who <- [@human, nil] do
        params = %{"chat_id" => @chat, "name" => "New", "user_ids" => []}
        call = fn -> module.call("agt_x", connect, api, params) end
        answer = if who, do: as.(who, call), else: call.()
        assert {:error, message} = answer
        assert message =~ "only its lead", api
      end

      refute_received {:open_api, _method, ["im", "v1", "chats" | _], _body}

      assert {:ok, _} =
               as.(@lead, fn ->
                 module.call("agt_x", connect, "#{provider}.join_chat", %{"chat_id" => @chat})
               end)

      assert_received {:open_api, "PATCH", ["im", "v1", "chats", @chat, "members", "me_join"], _}
    end
  end

  for provider <- ~w(feishu lark) do
    @tag provider: provider, kind: "secret"
    test "#{provider}: an unknown project_kind admits nothing", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:deny, :unknown_project_kind} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, p2p("om_p2p"))

      assert {:ok, _ack} = socket(provider, connect, p2p("om_p2p"))
      refute router_input?(group_id, source(connect, "om_p2p"))
      refute_received {:mirror, _kind, _row}
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: a Group that cannot be read fails the callback so it comes again", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      for deliver <- [&socket/3, &request_url/3] do
        SalixStore.S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_group(group_id)})
        assert {:error, _reason} = deliver.(provider, connect, p2p("om_p2p"))
      end

      refute router_input?(group_id, source(connect, "om_p2p"))
      refute_received {:mirror, _kind, _row}
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: deny_external blocks external and missing-tenant actors before mirror, triage, Router, or join requests",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      connect = Map.put(connect, "tenant_key", "tk_gate")
      lead_key = "provider_user|#{connect["connect_id"]}|#{@lead}"

      # Even with restricted: false (or restricted: true with leads), external actors
      # are denied hard: no mirror, no Router, and no whitelist request card.
      for restricted <- [false, true] do
        SalixAgent.TestSupport.create_control_group!(group_id, %{
          "lead_principals" => [lead_key],
          "inbound_whitelist" => %{
            "restricted" => restricted,
            "members" => [],
            "deny_external" => true
          }
        })

        external_mention =
          put_in(mention("om_ext_m_#{restricted}"), ["event", "sender", "tenant_key"], "tk_ext")

        missing_tenant_mention = mention("om_notk_#{restricted}")

        external_p2p =
          put_in(p2p("om_ext_p2p_#{restricted}"), ["event", "sender", "tenant_key"], "tk_ext")

        external_card =
          put_in(card("om_ext_card_#{restricted}"), ["event", "operator", "tenant_key"], "tk_ext")

        external_join =
          put_in(
            chat_join("ev_ext_join_#{restricted}"),
            ["event", "operator_tenant_key"],
            "tk_ext"
          )

        cross_tenant_menu =
          put_in(menu("ev_ext_menu_#{restricted}"), ["header", "tenant_key"], "tk_ext")

        for env <- [
              external_mention,
              missing_tenant_mention,
              external_p2p,
              external_card,
              external_join,
              cross_tenant_menu
            ] do
          assert {:deny, :external_sender} =
                   SalixIM.LarkSuiteInboundGate.admit(provider, connect, env)
        end

        for deliver <- [&socket/3, &request_url/3] do
          assert ignored_answer?(
                   provider,
                   deliver.(provider, connect, external_mention),
                   :external_sender
                 )

          assert ignored_answer?(
                   provider,
                   deliver.(provider, connect, external_p2p),
                   :external_sender
                 )
        end

        refute router_input?(group_id, source(connect, "om_ext_m_#{restricted}"))
        refute router_input?(group_id, source(connect, "om_ext_p2p_#{restricted}"))
        refute_received {:mirror, _kind, _row}
        refute_received {:open_api, "POST", ["im", "v1", "messages"], _body}
      end

      # Same-tenant actors pass the external check (including bot menus, which carry
      # no operator.tenant_key in the platform schema) and non-actor events pass.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{
          "restricted" => false,
          "members" => [],
          "deny_external" => true
        }
      })

      internal_mention =
        put_in(mention("om_int_m"), ["event", "sender", "tenant_key"], "tk_gate")

      internal_card =
        put_in(card("om_int_card"), ["event", "operator", "tenant_key"], "tk_gate")

      internal_join =
        put_in(chat_join("ev_int_join"), ["event", "operator_tenant_key"], "tk_gate")

      internal_menu = menu("ev_int_menu")

      for env <- [internal_mention, internal_card, internal_join, internal_menu, recall("om_r")] do
        assert :allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, env)
      end

      assert {:ok, _} = socket(provider, connect, internal_mention)
      assert router_input?(group_id, source(connect, "om_int_m"))

      # CatchUp envelopes preserve header.tenant_key and sender.tenant_key so
      # reconnect catch-up admits internal senders and blocks external ones.
      catch_up_internal =
        SalixIM.LarkSocket.CatchUp.envelope(connect, %{
          "message_id" => "om_cu_int",
          "chat_id" => @chat,
          "chat_type" => "group",
          "msg_type" => "text",
          "body" => %{"content" => Jason.encode!(%{"text" => "hello"})},
          "sender" => %{
            "id" => @human,
            "sender_type" => "user",
            "tenant_key" => "tk_gate"
          }
        })

      catch_up_external =
        SalixIM.LarkSocket.CatchUp.envelope(connect, %{
          "message_id" => "om_cu_ext",
          "chat_id" => @chat,
          "chat_type" => "group",
          "msg_type" => "text",
          "body" => %{"content" => Jason.encode!(%{"text" => "hello"})},
          "sender" => %{
            "id" => @human,
            "sender_type" => "user",
            "tenant_key" => "tk_ext"
          }
        })

      assert :allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, catch_up_internal)

      assert {:deny, :external_sender} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, catch_up_external)
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: department_principals admits department members on standard Groups but never bypasses cxo",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      key = "provider_user|#{connect["connect_id"]}|#{@human}"

      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{"restricted" => true, "members" => []},
        "department_principals" => [key]
      })

      assert :allow = SalixIM.LarkSuiteInboundGate.admit(provider, connect, mention("om_dept"))
      assert {:ok, _} = socket(provider, connect, mention("om_dept"))
      assert router_input?(group_id, source(connect, "om_dept"))

      # cxo Groups still admit only inbound_whitelist.members (org owners).
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "project_kind" => "cxo",
        "inbound_whitelist" => %{"restricted" => true, "members" => []},
        "department_principals" => [key]
      })

      assert {:deny, :not_in_inbound_whitelist} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, p2p("om_cxo_dept"))
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: backfill_policy and admit_history_item? filter external senders fail-closed when deny_external is true",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      connect = Map.put(connect, "tenant_key", "tk_gate")

      # With deny_external off, backfill admits all history items.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{"restricted" => false, "members" => []}
      })

      assert {:ok, %{deny_external: false} = open_policy} =
               SalixIM.LarkSuiteInboundGate.backfill_policy(connect)

      external_item = %{
        "message_id" => "om_hist_ext",
        "sender" => %{"id" => "ou_ext", "sender_type" => "user", "tenant_key" => "tk_other"}
      }

      assert SalixIM.LarkSuiteInboundGate.admit_history_item?(connect, open_policy, external_item)

      # With deny_external on, only same-tenant history items with known connect tenant_key pass.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{
          "restricted" => false,
          "members" => [],
          "deny_external" => true
        }
      })

      assert {:ok, %{deny_external: true} = strict_policy} =
               SalixIM.LarkSuiteInboundGate.backfill_policy(connect)

      internal_item = %{
        "message_id" => "om_hist_int",
        "sender" => %{"id" => @human, "sender_type" => "user", "tenant_key" => "tk_gate"}
      }

      missing_sender_tenant = %{
        "message_id" => "om_hist_missing",
        "sender" => %{"id" => @human, "sender_type" => "user"}
      }

      assert SalixIM.LarkSuiteInboundGate.admit_history_item?(
               connect,
               strict_policy,
               internal_item
             )

      refute SalixIM.LarkSuiteInboundGate.admit_history_item?(
               connect,
               strict_policy,
               external_item
             )

      refute SalixIM.LarkSuiteInboundGate.admit_history_item?(
               connect,
               strict_policy,
               missing_sender_tenant
             )

      refute SalixIM.LarkSuiteInboundGate.admit_history_item?(
               Map.delete(connect, "tenant_key"),
               strict_policy,
               internal_item
             )
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: deny_external runs before strict_governance on external chat_join and silently blocks the chat; reactions are gated",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      connect = Map.put(connect, "tenant_key", "tk_gate")

      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "strict_governance" => true,
        "lead_principals" => ["provider_user|#{connect["connect_id"]}|ou_lead"],
        "inbound_whitelist" => %{
          "restricted" => true,
          "members" => [],
          "deny_external" => true
        }
      })

      external_join =
        put_in(chat_join("ev_ext_gov_join"), ["event", "operator_tenant_key"], "tk_other")

      assert {:deny, :external_sender} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, external_join)

      assert ignored_answer?(
               provider,
               socket(provider, connect, external_join),
               :external_sender
             )

      # The unauthorized chat was still silently blocked under strict governance,
      # without posting a welcome or sending lead notification DMs.
      assert SalixIM.SwarmGovernance.blocked?(connect, @chat) == true
      refute_received {:open_api, "POST", ["im", "v1", "messages"], _body}

      # Reaction callbacks from unlisted or external users are denied.
      unlisted_reaction = %{
        "schema" => "2.0",
        "header" => %{
          "app_id" => connect["app_id"],
          "event_type" => "im.message.reaction.created_v1",
          "event_id" => "ev_react_1",
          "tenant_key" => "tk_gate"
        },
        "event" => %{
          "operator_type" => "user",
          "user_id" => %{"open_id" => "ou_outsider"},
          "reaction_type" => %{"emoji_type" => "THUMBSUP"}
        }
      }

      external_reaction =
        put_in(unlisted_reaction, ["event", "user_id", "tenant_key"], "tk_other")

      assert {:deny, :external_sender} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, external_reaction)

      assert {:deny, :not_in_inbound_whitelist} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, unlisted_reaction)
    end
  end
end
