defmodule SalixIM.LarkSuiteWhitelistRequestsTest do
  @moduledoc """
  Join requests for a `"standard"` Swarm's inbound whitelist
  (`SalixIM.LarkSuiteWhitelistRequests`), on the request URL and the long
  connection of Feishu and Lark: who is asked, how often, who may decide,
  and what a decision writes.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{
    Conversations,
    LarkInbound,
    LarkSuiteWhitelistRequests,
    ProviderHTTP,
    RouterConversationInput
  }

  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Ids, Keys}

  @bot "ou_bot_self"
  @applicant "ou_alice"
  @lead "ou_lead"
  @other_lead "ou_lead_two"
  @chat "oc_department"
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

      # A test may script a directory or chat read by its path.
      scripted = SystemsRuntime.get_env(:salix_im, :whitelist_test_api, %{})

      data =
        case path do
          _scripted when is_map_key(scripted, path) ->
            case scripted[path] do
              :error -> %{"code" => 40_004, "msg" => "no permission"}
              data -> %{"code" => 0, "msg" => "ok", "data" => data}
            end

          ["auth", "v3", "tenant_access_token", "internal"] ->
            %{"code" => 0, "tenant_access_token" => "t", "expire" => 7200}

          # The directory names the applicant's department.
          ["contact", "v3", "users", "ou_alice"] ->
            %{"code" => 0, "data" => %{"user" => %{"department_ids" => ["od_sales"]}}}

          ["contact", "v3", "departments", "od_sales"] ->
            %{"code" => 0, "data" => %{"department" => %{"name" => "Field Sales"}}}

          ["im", "v1", "messages"] ->
            if SystemsRuntime.get_env(:salix_im, :whitelist_test_send_fails) do
              %{"code" => 230_002, "msg" => "bot not available"}
            else
              message_id = "om_to_" <> body["receive_id"]
              %{"code" => 0, "msg" => "ok", "data" => %{"message_id" => message_id}}
            end

          _other ->
            %{"code" => 0, "msg" => "ok", "data" => %{"message_id" => "om_patched"}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(data))
    end
  end

  defmodule Capture do
    @moduledoc "Mirror outboxes: each row is reported to the test."
    def append(row, kind), do: report({:mirror, kind, row})
    def record_batch(_rows), do: :ok

    defp report(message) do
      SystemsRuntime.Proc.send(SystemsRuntime.get_env(:salix_im, :whitelist_test_pid), message)
      :ok
    end
  end

  defmodule Decisions do
    @moduledoc "The whitelist port: adds as in production, and reports each card decision."
    @behaviour SalixIM.Ports.InboundWhitelist

    @impl true
    def add_member(group_id, key), do: Salix.Bindings.InboundWhitelist.add_member(group_id, key)

    @impl true
    def record_decision(group_id, facts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_im, :whitelist_test_pid),
        {:decision, group_id, facts}
      )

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
      SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
    }

    api_base = BanditServer.serve_plug!(API, SystemsRuntime.Proc.self()) <> "/open-apis"
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, api_base)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, api_base)
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    for {key, value} <- [
          whitelist_test_pid: SystemsRuntime.Proc.self(),
          feishu_message_mirror_mod: Capture,
          feishu_message_mirror_outbox: Capture,
          lark_message_record_mod: Capture,
          lark_message_record_outbox: Capture,
          inbound_whitelist_mod: Decisions,
          provider_app_store_mod: AppStore
        ],
        do: SystemsRuntime.Test.put_env(:salix_im, key, value)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)

      for {key, value} <-
            Enum.zip([:feishu_api_base_url, :lark_api_base_url], Tuple.to_list(prev_api)) do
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

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    provider = ctx.provider
    connect_id = "con_#{provider}_#{suffix}"
    key = &"provider_user|#{connect_id}|#{&1}"

    SalixAgent.TestSupport.create_control_group!(
      group_id,
      %{
        "name" => "Sales Swarm",
        "router_agent_id" => router["agent_id"],
        "billing_owner" => %{"salix_tenant_id" => tenant_id},
        "lead_principals" => [key.(@lead), key.(@other_lead)],
        "inbound_whitelist" => %{"restricted" => true, "members" => []}
      }
      |> then(&if(ctx[:kind], do: Map.put(&1, "project_kind", ctx.kind), else: &1))
    )

    connect = %{
      "provider" => provider,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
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

    {:ok, _created} = CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), connect)

    %{group_id: group_id, connect: connect, key: key}
  end

  # ---- events ----

  defp header(event_id, event_type),
    do: %{
      "event_id" => event_id,
      "event_type" => event_type,
      "tenant_key" => "tk_whitelist",
      "token" => @token
    }

  defp message(message_id, opts) do
    %{
      "schema" => "2.0",
      "header" => header("ev_" <> message_id, "im.message.receive_v1"),
      "event" => %{
        "sender" => %{
          "sender_id" => %{"open_id" => Keyword.get(opts, :from, @applicant)},
          "sender_type" => "user",
          "tenant_key" => Keyword.get(opts, :tenant_key, "tk_whitelist")
        },
        "message" => %{
          "message_id" => message_id,
          "chat_id" => Keyword.get(opts, :chat_id, @chat),
          "chat_type" => Keyword.get(opts, :chat_type, "group"),
          "message_type" => "text",
          "create_time" => "1795080000000",
          "content" => Jason.encode!(%{"text" => "a secret question"}),
          "mentions" => Keyword.get(opts, :mentions, [])
        }
      }
    }
  end

  defp p2p(message_id, opts \\ []),
    do: message(message_id, [chat_id: "oc_p2p_" <> message_id, chat_type: "p2p"] ++ opts)

  defp mention(message_id),
    do:
      message(message_id,
        mentions: [%{"key" => "@_user_1", "id" => %{"open_id" => @bot}, "name" => "SelfBot"}]
      )

  defp ambient(message_id), do: message(message_id, [])

  defp press(operator, card_message_id, value, event_id) do
    %{
      "schema" => "2.0",
      "header" => header(event_id, "card.action.trigger"),
      "event" => %{
        "operator" => %{"open_id" => operator},
        "action" => %{"tag" => "button", "value" => value},
        "context" => %{"open_message_id" => card_message_id, "open_chat_id" => "oc_p2p_lead"}
      }
    }
  end

  # ---- delivery ----

  defp socket("feishu", connect, env), do: ProviderHTTP.handle_feishu_socket_event(connect, env)
  defp socket("lark", connect, env), do: LarkInbound.handle_socket_event(connect, env)

  defp request_url("feishu", connect, env),
    do:
      ProviderHTTP.handle_feishu_event(
        Map.put(connect, "events", "webhook"),
        env,
        [],
        Jason.encode!(env)
      )

  defp request_url("lark", connect, env),
    do:
      LarkInbound.handle_event(Map.put(connect, "events", "webhook"), env, [], Jason.encode!(env))

  # ---- what happened ----

  # The cards sent, by recipient, with the approve and reject values.
  defp cards_sent do
    collect()
    |> Enum.flat_map(fn
      {:open_api, "POST", ["im", "v1", "messages"], %{"msg_type" => "interactive"} = body} ->
        card = Jason.decode!(body["content"])

        values =
          for %{"tag" => "button", "behaviors" => [%{"value" => value}]} <-
                card["body"]["elements"],
              into: %{},
              do: {value["decision"], value}

        [{body["receive_id"], %{card: card, values: values}}]

      _other ->
        []
    end)
  end

  # Takes the OpenAPI calls already in the mailbox, oldest first.
  defp collect do
    {:messages, messages} = Process.info(self(), :messages)
    calls = Enum.filter(messages, &match?({:open_api, _method, _path, _body}, &1))
    for call <- calls, do: assert_received(^call)
    calls
  end

  defp message_posts,
    do: for({:open_api, "POST", ["im", "v1", "messages"], body} <- collect(), do: body)

  defp request_key(connect),
    do:
      Keys.ctl_im_whitelist_request(
        connect["group_id"],
        Keys.whitelist_request_slot(connect["connect_id"], @applicant)
      )

  defp members(group_id) do
    {:ok, group} = CasRecord.get(Keys.ctl_group(group_id))
    get_in(group, ["inbound_whitelist", "members"])
  end

  defp router_input?(group_id, connect, message_id) do
    {:ok, conversation} = RouterConversationInput.ensure(group_id)

    {:ok, messages} =
      Conversations.list_group_conversation_messages(
        group_id,
        conversation["conversation_id"],
        limit: 100
      )

    source = "im_provider:#{connect["provider"]}:#{connect["connect_id"]}:#{message_id}"

    Enum.any?(
      messages,
      &(get_in(&1, ["agent_input", :trusted_origin, "source_message_id"]) == source)
    )
  end

  # Answered to the platform, so it does not send the event again: the
  # Feishu request URL reports an ignored event as `{:error, {:ignored, _}}`.
  defp answered?({:ok, _answer}), do: true
  defp answered?({:error, {:ignored, _reason}}), do: true
  defp answered?(_other), do: false

  # The toast and card the platform shows the presser.
  defp shown({:ok, %{"toast" => _} = response}), do: response
  defp shown(other), do: flunk("no card answer: #{inspect(other)}")

  defp card_text(%{"card" => %{"data" => card}}),
    do: Enum.map_join(card["body"]["elements"], "\n", &(&1["content"] || ""))

  defp card_text(card) when is_map(card),
    do: Enum.map_join(card["body"]["elements"], "\n", &(&1["content"] || ""))

  defp ask!(provider, connect) do
    assert answered?(socket(provider, connect, p2p("om_ask")))
    cards = Map.new(cards_sent())
    assert Map.keys(cards) |> Enum.sort() == Enum.sort([@lead, @other_lead])
    cards
  end

  for provider <- ~w(feishu lark) do
    @tag provider: provider
    test "#{provider}: a private message asks each lead once and is kept nowhere", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      for {deliver, id} <- [{&socket/3, "om_one"}, {&request_url/3, "om_two"}],
          do: assert(answered?(deliver.(provider, connect, p2p(id))))

      calls = collect()

      cards =
        for {:open_api, "POST", ["im", "v1", "messages"], %{"msg_type" => "interactive"} = body} <-
              calls,
            do: body

      assert Enum.sort(Enum.map(cards, & &1["receive_id"])) == Enum.sort([@lead, @other_lead])

      for body <- cards do
        text = card_text(Jason.decode!(body["content"]))
        assert text =~ "<at id=#{@applicant}></at>"
        assert text =~ "Sales Swarm"
        refute text =~ "a secret question"
      end

      # The applicant is told once that a lead was asked.
      assert [notice] =
               for(
                 {:open_api, "POST", ["im", "v1", "messages"], %{"msg_type" => "text"} = b} <-
                   calls,
                 do: b
               )

      assert notice["receive_id"] == @applicant
      refute notice["content"] =~ "a secret question"

      # It names the leads who were asked, so the applicant knows whom to ask.
      notice_text = Jason.decode!(notice["content"])["text"]
      assert notice_text =~ ~s(<at user_id="#{@lead}"></at>)
      assert notice_text =~ ~s(<at user_id="#{@other_lead}"></at>)

      # A mention in a group while the request is pending asks nobody again.
      assert answered?(socket(provider, connect, mention("om_three")))
      assert cards_sent() == []

      # The private messages are kept nowhere, the group mention only in the
      # mirror (PR3a), and none reaches the Router.
      assert_received {:mirror, "message", %{"message_id" => "om_three"}}
      refute_received {:mirror, _kind, _row}
      for id <- ~w(om_one om_two om_three), do: refute(router_input?(group_id, connect, id))
      assert members(group_id) == []
    end

    @tag provider: provider
    test "#{provider}: the card says the applicant is internal and names their department; an outsider is never asked about",
         ctx do
      %{connect: connect} = ctx
      provider = connect["provider"]

      # Another tenant's person, or one whose tenant is unknown, while
      # `deny_external` is off: refused by the whitelist, and nobody is asked.
      for {id, tenant_key} <- [{"om_ext", "tk_other"}, {"om_unknown", ""}] do
        assert answered?(socket(provider, connect, p2p(id, tenant_key: tenant_key)))
        assert cards_sent() == []
      end

      assert answered?(socket(provider, connect, p2p("om_internal")))
      cards = cards_sent()
      assert length(cards) == 2

      for {_lead, %{card: card}} <- cards do
        text = card_text(card)

        if provider == "feishu" do
          assert text =~ "身份：本企业成员"
          assert text =~ "部门：Field Sales"
        else
          assert text =~ "a member of your organization"
          assert text =~ "Department: Field Sales"
        end
      end
    end

    @tag provider: provider
    test "#{provider}: each request is graded once; the card and the pending list show it", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      connect_id = connect["connect_id"]
      user = &["contact", "v3", "users", &1]
      dept = &["contact", "v3", "departments", &1]

      SystemsRuntime.Test.put_env(:salix_im, :whitelist_test_api, %{
        # A member of a sub-department of a selected one.
        user.("ou_child") => %{"user" => %{"department_ids" => ["od_team"]}},
        user.("ou_guest") => %{"user" => %{"department_ids" => ["od_team"]}},
        dept.("od_team") => %{
          "department" => %{"name" => "Team", "parent_department_id" => "od_root"}
        },
        dept.("od_root") => %{"department" => %{"name" => "Root", "parent_department_id" => "0"}},
        # A member of another department.
        user.("ou_other") => %{"user" => %{"department_ids" => ["od_ops"]}},
        dept.("od_ops") => %{"department" => %{"name" => "Ops", "parent_department_id" => "0"}},
        # No department, and nobody the directory knows.
        user.("ou_nodept") => %{"user" => %{"department_ids" => []}},
        user.("ou_ghost") => :error,
        # A group marked external, and one whose read fails.
        ["im", "v1", "chats", "oc_external"] => %{"external" => true},
        ["im", "v1", "chats", "oc_unknown"] => :error
      })

      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{
          "restricted" => true,
          "members" => [],
          "departments" => [
            %{
              "connect_id" => connect_id,
              "department_id" => "od_root",
              "include_children" => true
            }
          ]
        }
      })

      mention_in = fn id, from, chat ->
        message(id,
          from: from,
          chat_id: chat,
          mentions: [%{"key" => "@_user_1", "id" => %{"open_id" => @bot}, "name" => "SelfBot"}]
        )
      end

      asks = [
        {p2p("om_child", from: "ou_child"), "normal", "in_department", "grey"},
        {p2p("om_other", from: "ou_other"), "attention", "other_department", "orange"},
        {p2p("om_nodept", from: "ou_nodept"), "high", "no_department", "red"},
        {p2p("om_ghost", from: "ou_ghost"), "high", "no_directory", "red"},
        {mention_in.("om_ext", "ou_guest", "oc_external"), "high", "external_chat", "red"},
        # The chat read failing grades high, and the cards still go out.
        {mention_in.("om_unk", @applicant, "oc_unknown"), "high", "chat_unknown", "red"}
      ]

      for {env, level, reason, template} <- asks do
        from = get_in(env, ["event", "sender", "sender_id", "open_id"])
        _ = collect()
        assert answered?(socket(provider, connect, env))
        cards = cards_sent()
        assert length(cards) == 2, "#{from} #{reason}"

        for {_lead, %{card: card}} <- cards do
          assert card["header"]["template"] == template
          assert card["header"]["title"]["content"] =~ " · "
        end

        {:ok, record} =
          CasRecord.get(
            Keys.ctl_im_whitelist_request(group_id, Keys.whitelist_request_slot(connect_id, from))
          )

        assert {record["level"], record["reason"]} == {level, reason}
      end

      {:ok, pending} = LarkSuiteWhitelistRequests.pending(group_id)

      assert pending |> Enum.map(&{&1["id"], &1["level"], &1["reason"]}) |> Enum.sort() ==
               Enum.sort([
                 {"ou_child", "normal", "in_department"},
                 {"ou_other", "attention", "other_department"},
                 {"ou_nodept", "high", "no_department"},
                 {"ou_ghost", "high", "no_directory"},
                 {"ou_guest", "high", "external_chat"},
                 {@applicant, "high", "chat_unknown"}
               ])

      assert Enum.find(pending, &(&1["id"] == "ou_child"))["department"] == "Team"
    end

    @tag provider: provider
    test "#{provider}: a group mention asks; plain group talk does not", ctx do
      %{connect: connect} = ctx
      provider = connect["provider"]

      assert answered?(request_url(provider, connect, ambient("om_ambient")))
      assert cards_sent() == []

      assert answered?(socket(provider, connect, mention("om_mention")))
      cards = cards_sent()
      assert Enum.sort(Enum.map(cards, &elem(&1, 0))) == Enum.sort([@lead, @other_lead])

      for {_lead, %{card: card}} <- cards,
          do: assert(card_text(card) =~ if(provider == "feishu", do: "@ 机器人", else: "mentioned"))

      # Nothing is said to the applicant in the group.
      refute Enum.any?(collect(), &match?({:open_api, "POST", _, %{"msg_type" => "text"}}, &1))
    end

    @tag provider: provider
    test "#{provider}: the lead who got the card approves; the applicant is let in", ctx do
      %{connect: connect, group_id: group_id, key: key} = ctx
      provider = connect["provider"]
      cards = ask!(provider, connect)
      approve = cards[@lead].values["approve"]

      # Another lead pressing this lead's card decides nothing.
      answer =
        socket(provider, connect, press(@other_lead, "om_to_" <> @lead, approve, "ev_wrong"))

      assert shown(answer)["toast"]["type"] == "error"
      refute Map.has_key?(shown(answer), "card")
      assert members(group_id) == []

      # A value naming another request decides nothing.
      forged = Map.put(approve, "request_id", String.duplicate("0", 32))
      answer = socket(provider, connect, press(@lead, "om_to_" <> @lead, forged, "ev_forged"))
      refute Map.has_key?(shown(answer), "card")
      assert members(group_id) == []

      for {deliver, event_id} <- [{&request_url/3, "ev_approve"}, {&socket/3, "ev_again"}] do
        response =
          shown(deliver.(provider, connect, press(@lead, "om_to_" <> @lead, approve, event_id)))

        assert response["toast"]["type"] == "success"
        assert response["card"]["data"]["header"]["template"] == "green"
        assert card_text(response) =~ "<at id=#{@lead}></at>"
        refute Enum.any?(response["card"]["data"]["body"]["elements"], &(&1["tag"] == "button"))
      end

      assert members(group_id) == [key.(@applicant)]

      # Nothing is pending once a lead decided.
      assert {:ok, []} = LarkSuiteWhitelistRequests.pending(group_id)

      # The decision reaches CFT's audit once.
      connect_id = connect["connect_id"]

      assert_received {:decision, ^group_id,
                       %{"decision" => "approved", "connect_id" => ^connect_id, "via" => "p2p"}}

      refute_received {:decision, _, _}

      # The other lead's card says it was decided, once, in the same green
      # card: approved, by whom and when.
      patches = for {:open_api, "PATCH", path, body} <- collect(), do: {path, body}
      assert [{["im", "v1", "messages", "om_to_" <> @other_lead], body}] = patches
      patched = Jason.decode!(body["content"])
      assert patched["header"]["template"] == "green"
      assert card_text(patched) =~ "<at id=#{@lead}></at>"
      assert card_text(patched) =~ "<local_datetime"

      # A reject after the approval changes nothing.
      reject = cards[@other_lead].values["reject"]

      _ =
        socket(provider, connect, press(@other_lead, "om_to_" <> @other_lead, reject, "ev_late"))

      assert members(group_id) == [key.(@applicant)]

      # The applicant now reaches the Router.
      assert {:ok, _} = socket(provider, connect, p2p("om_after"))
      assert router_input?(group_id, connect, "om_after")
      assert cards_sent() == []
    end

    @tag provider: provider
    test "#{provider}: a reject leaves the whitelist; asking again waits a day", ctx do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      cards = ask!(provider, connect)
      reject = cards[@other_lead].values["reject"]

      response =
        shown(
          request_url(
            provider,
            connect,
            press(@other_lead, "om_to_" <> @other_lead, reject, "ev_no")
          )
        )

      assert card_text(response) =~ "<at id=#{@other_lead}></at>"
      assert response["card"]["data"]["header"]["template"] == "grey"
      assert members(group_id) == []
      assert_received {:decision, ^group_id, %{"decision" => "rejected"}}

      assert [
               {["im", "v1", "messages", "om_to_" <> @lead],
                %{"header" => %{"template" => "grey"}}}
             ] =
               for(
                 {:open_api, "PATCH", path, body} <- collect(),
                 do: {path, Jason.decode!(body["content"])}
               )

      approve = cards[@lead].values["approve"]
      _ = socket(provider, connect, press(@lead, "om_to_" <> @lead, approve, "ev_late"))
      assert members(group_id) == []

      _ = collect()
      assert answered?(socket(provider, connect, p2p("om_again")))
      assert cards_sent() == []

      SystemsClock.advance(24 * 60 * 60 * 1000 + 1)
      assert answered?(socket(provider, connect, p2p("om_next_day")))
      assert length(cards_sent()) == 2
    end

    @tag provider: provider
    test "#{provider}: a lead removed since the card was sent cannot approve", ctx do
      %{connect: connect, group_id: group_id, key: key} = ctx
      provider = connect["provider"]
      cards = ask!(provider, connect)

      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "lead_principals" => [key.(@lead)]
      })

      approve = cards[@other_lead].values["approve"]

      for deliver <- [&socket/3, &request_url/3] do
        answer =
          deliver.(
            provider,
            connect,
            press(@other_lead, "om_to_" <> @other_lead, approve, "ev_old")
          )

        refute match?({:ok, %{"card" => _}}, answer)
      end

      assert members(group_id) == []

      # With the whitelist off the gate admits the press; the request still
      # asks for a lead of the Group now.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{"restricted" => false, "members" => []}
      })

      answer =
        socket(provider, connect, press(@other_lead, "om_to_" <> @other_lead, approve, "ev_off"))

      assert shown(answer)["toast"]["type"] == "error"
      assert members(group_id) == []
    end

    @tag provider: provider
    test "#{provider}: a full whitelist is not overwritten", ctx do
      %{connect: connect, group_id: group_id, key: key} = ctx
      provider = connect["provider"]
      cards = ask!(provider, connect)
      full = for n <- 1..500, do: key.("ou_member_#{n}")

      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{"restricted" => true, "members" => full}
      })

      approve = cards[@lead].values["approve"]
      answer = socket(provider, connect, press(@lead, "om_to_" <> @lead, approve, "ev_full"))
      assert shown(answer)["toast"]["type"] == "error"
      refute Map.has_key?(shown(answer), "card")
      assert members(group_id) == full

      # The request is pending again: once there is room, the same card works.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{"restricted" => true, "members" => tl(full)}
      })

      answer = socket(provider, connect, press(@lead, "om_to_" <> @lead, approve, "ev_room"))
      assert shown(answer)["card"]
      assert members(group_id) == tl(full) ++ [key.(@applicant)]
    end

    for kind <- ~w(cxo privacy) do
      @tag provider: provider, kind: kind
      test "#{provider}: a #{kind} Swarm never asks", ctx do
        %{connect: connect} = ctx
        provider = connect["provider"]

        for env <- [p2p("om_p2p"), mention("om_mention")],
            do: assert(:ok = LarkSuiteWhitelistRequests.request(provider, connect, env))

        assert cards_sent() == []

        # Through the whole inbound path too, on both ways in.
        for {deliver, id} <- [{&socket/3, "om_s"}, {&request_url/3, "om_u"}] do
          _answer = deliver.(provider, connect, p2p(id <> "_p2p"))
          _answer = deliver.(provider, connect, mention(id <> "_mention"))
        end

        assert cards_sent() == []
      end
    end

    @tag provider: provider
    test "#{provider}: a recipient decides before the cards were kept; nobody else does", ctx do
      %{connect: connect, group_id: group_id, key: key} = ctx
      provider = connect["provider"]
      cards = ask!(provider, connect)

      # The cards went out but were never written back (the node stopped).
      request = request_key(connect)

      {:ok, _} =
        CasRecord.update(request, fn current ->
          current
          |> Map.put("status", "sending")
          |> Map.put("cards", %{})
        end)

      # A lead added since is no recipient of this request.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "lead_principals" => [key.(@lead), key.(@other_lead), key.("ou_lead_three")]
      })

      approve = cards[@lead].values["approve"]

      answer =
        socket(provider, connect, press("ou_lead_three", "om_to_ou_lead_three", approve, "ev_3"))

      assert shown(answer)["toast"]["type"] == "error"
      assert members(group_id) == []

      response =
        shown(request_url(provider, connect, press(@lead, "om_to_" <> @lead, approve, "ev_1")))

      assert card_text(response) =~ "<at id=#{@lead}></at>"
      assert members(group_id) == [key.(@applicant)]
    end

    @tag provider: provider
    test "#{provider}: an expired request updates all cards to grey", ctx do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      cards = ask!(provider, connect)
      approve = cards[@lead].values["approve"]

      SystemsClock.advance(7 * 24 * 60 * 60 * 1000 + 1)

      response =
        shown(socket(provider, connect, press(@lead, "om_to_" <> @lead, approve, "ev_expired")))

      assert response["card"]["data"]["header"]["template"] == "grey"
      refute Enum.any?(response["card"]["data"]["body"]["elements"], &(&1["tag"] == "button"))
      assert members(group_id) == []

      assert [
               {["im", "v1", "messages", "om_to_" <> @other_lead],
                %{"header" => %{"template" => "grey"}}}
             ] =
               for(
                 {:open_api, "PATCH", path, body} <- collect(),
                 do: {path, Jason.decode!(body["content"])}
               )
    end

    @tag provider: provider
    test "#{provider}: a press on a Group that is gone answers without a decision", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      cards = ask!(provider, connect)
      _ = SalixStore.S3.delete(Keys.ctl_group(group_id))

      for deliver <- [&socket/3, &request_url/3] do
        answer =
          deliver.(
            provider,
            connect,
            press(@lead, "om_to_" <> @lead, cards[@lead].values["approve"], "ev_gone")
          )

        case answer do
          {:ok, body} when is_map(body) -> refute Map.has_key?(body, "card")
          {:error, {:ignored, :group_not_found}} -> :ok
        end
      end
    end

    @tag provider: provider
    test "#{provider}: messages at once ask once; an expired card is replaced", ctx do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)
      %{connect: connect, group_id: group_id, key: key} = ctx
      provider = connect["provider"]

      results =
        1..4
        |> Enum.map(fn i ->
          SystemsRuntime.Task.async(fn -> socket(provider, connect, p2p("om_c#{i}")) end)
        end)
        |> Enum.map(&SystemsRuntime.Task.await(&1, :infinity))

      assert Enum.all?(results, &answered?/1), inspect(results)
      old = Map.new(cards_sent())
      assert Enum.sort(Map.keys(old)) == Enum.sort([@lead, @other_lead])

      SystemsClock.advance(7 * 24 * 60 * 60 * 1000 + 1)

      response =
        shown(
          socket(
            provider,
            connect,
            press(@lead, "om_to_" <> @lead, old[@lead].values["approve"], "ev_old")
          )
        )

      refute Enum.any?(response["card"]["data"]["body"]["elements"], &(&1["tag"] == "button"))
      assert members(group_id) == []

      new = ask!(provider, connect)

      assert new[@lead].values["approve"]["request_id"] !=
               old[@lead].values["approve"]["request_id"]

      _ =
        socket(
          provider,
          connect,
          press(@lead, "om_to_" <> @lead, old[@lead].values["approve"], "ev_stale")
        )

      assert members(group_id) == []

      _ =
        socket(
          provider,
          connect,
          press(@lead, "om_to_" <> @lead, new[@lead].values["approve"], "ev_new")
        )

      assert members(group_id) == [key.(@applicant)]
    end

    @tag provider: provider
    test "#{provider}: when no card goes out, asking again waits five minutes", ctx do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)
      %{connect: connect} = ctx
      provider = connect["provider"]
      SystemsRuntime.put_env(:salix_im, :whitelist_test_send_fails, true)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :whitelist_test_send_fails) end)

      assert answered?(socket(provider, connect, p2p("om_fail")))
      assert length(message_posts()) == 2

      assert answered?(socket(provider, connect, p2p("om_fail_again")))
      assert message_posts() == []

      SystemsClock.advance(5 * 60 * 1000 + 1)
      SystemsRuntime.delete_env(:salix_im, :whitelist_test_send_fails)
      assert answered?(socket(provider, connect, p2p("om_later")))
      assert length(cards_sent()) == 2
    end

    @tag provider: provider
    test "#{provider}: a connect with no lead asks nobody", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      SalixAgent.TestSupport.create_control_group!(group_id, %{"lead_principals" => []})

      assert answered?(socket(provider, connect, p2p("om_nobody")))
      assert collect() == []
    end
  end

  @tag provider: "feishu"
  test "the pending list finds a new request among more than 1,000 old ones and prunes 200",
       ctx do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    %{connect: connect, group_id: group_id} = ctx

    for n <- 1..1_100 do
      slot = Keys.whitelist_request_slot(connect["connect_id"], "ou_old_#{n}")

      {:ok, _} =
        CasRecord.create(Keys.ctl_im_whitelist_request(group_id, slot), %{
          "request_id" => String.duplicate("a", 32),
          "slot" => slot,
          "connect_id" => connect["connect_id"],
          "applicant_open_id" => "ou_old_#{n}",
          "status" => "approved",
          "created_at" => 1,
          "decided_at" => 1
        })
    end

    SystemsClock.advance(9 * 24 * 60 * 60 * 1000)
    assert answered?(socket("feishu", connect, p2p("om_new")))

    assert {:ok, [%{"id" => @applicant}]} = LarkSuiteWhitelistRequests.pending(group_id)

    {:ok, left} = SalixStore.S3.list_all(Keys.ctl_im_whitelist_requests_prefix(group_id))
    assert length(left) == 1_100 - 200 + 1
  end
end
