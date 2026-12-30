defmodule SalixIM.PrivacyCftRouterTest do
  @moduledoc """
  The global privacy Feishu / Lark bot (`SalixIM.PrivacyCftRouter`): a
  `privacy` Group's connect routes each chat to its own Worker and Task, on
  the request URL and the long connection of both providers, and keeps
  nothing else of what it hears or says.
  """

  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_search_jobs]

  alias SalixIM.{
    Conversations,
    LarkInbound,
    PrivacyCftRouter,
    ProviderConnects,
    ProviderHTTP,
    RouterConversationInput
  }

  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Ids, Keys, PrivacyCftBindings, Repo}
  alias SalixStore.GroupTriage, as: TriageStore

  @bot "ou_bot_self"
  @human "ou_alice"
  @token "verification-token"
  @tenant_key "tk_home"
  @chat_a "oc_privacy_a"
  @chat_b "oc_privacy_b"
  @chat_ext "oc_privacy_external"
  @chat_unknown "oc_privacy_unknown"

  defmodule API do
    @moduledoc """
    Feishu's and Lark's OpenAPI. Every call is reported to the test. A chat
    read answers `external` for the chats the test knows and fails for any
    other; `om_bot_said` is the bot's own message.
    """
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)
      ["open-apis" | path] = conn.path_info

      if test_pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test_pid}, nil) do
        SystemsRuntime.Proc.send(test_pid, {:open_api, conn.method, path, body})
      end

      {status, data} =
        case {conn.method, path} do
          {_, ["auth", "v3", "tenant_access_token", "internal"]} ->
            {200, %{"code" => 0, "tenant_access_token" => "t", "expire" => 7200}}

          {"GET", ["im", "v1", "chats", "oc_privacy_a"]} ->
            # A test may turn chat A external, or make it unreadable, later.
            case SystemsRuntime.PersistentTerm.get({__MODULE__, :chat_a}, :internal) do
              :internal ->
                {200,
                 %{"code" => 0, "data" => %{"chat_id" => "oc_privacy_a", "external" => false}}}

              :external ->
                {200,
                 %{"code" => 0, "data" => %{"chat_id" => "oc_privacy_a", "external" => true}}}

              :unreadable ->
                {500, %{"code" => 99_991_400, "msg" => "unavailable"}}
            end

          {"GET", ["im", "v1", "chats", "oc_privacy_b"]} ->
            {200, %{"code" => 0, "data" => %{"chat_id" => "oc_privacy_b", "external" => false}}}

          {"GET", ["im", "v1", "chats", "oc_privacy_external"]} ->
            {200,
             %{"code" => 0, "data" => %{"chat_id" => "oc_privacy_external", "external" => true}}}

          {"GET", ["im", "v1", "chats", _unknown]} ->
            {500, %{"code" => 99_991_400, "msg" => "unavailable"}}

          {"GET", ["im", "v1", "messages", "om_bot_said"]} ->
            {200,
             %{
               "code" => 0,
               "data" => %{
                 "items" => [
                   %{
                     "message_id" => "om_bot_said",
                     "sender" => %{"id" => "ou_bot_self", "sender_type" => "app"}
                   }
                 ]
               }
             }}

          {"GET", ["im", "v1", "messages", "om_root"]} ->
            {200,
             %{
               "code" => 0,
               "data" => %{
                 "items" => [
                   %{
                     "message_id" => "om_root",
                     "chat_id" => "oc_privacy_a",
                     "sender" => %{"id" => "ou_bob", "sender_type" => "user"}
                   }
                 ]
               }
             }}

          {"GET", ["im", "v1", "messages", id]} ->
            {200,
             %{
               "code" => 0,
               "data" => %{
                 "items" => [
                   %{"message_id" => id, "sender" => %{"id" => "ou_bob", "sender_type" => "user"}}
                 ]
               }
             }}

          _other ->
            {200, %{"code" => 0, "msg" => "ok", "data" => %{"message_id" => "om_sent"}}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(data))
    end
  end

  defmodule Capture do
    @moduledoc "Mirror and record outboxes: each call is reported to the test."
    def append(row, kind), do: report({:mirror, kind, row})
    def record_batch(_rows), do: :ok

    defp report(message) do
      SystemsRuntime.Proc.send(SystemsRuntime.get_env(:salix_im, :privacy_test_pid), message)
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

    SystemsRuntime.PersistentTerm.put({API, :test_pid}, SystemsRuntime.Proc.self())
    SystemsRuntime.PersistentTerm.put({API, :chat_a}, :internal)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({API, :test_pid})
      SystemsRuntime.PersistentTerm.erase({API, :chat_a})
    end)

    api_base = BanditServer.serve_shared_plug!(API) <> "/open-apis"
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, api_base)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, api_base)
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    for {key, value} <- [
          privacy_test_pid: SystemsRuntime.Proc.self(),
          feishu_message_mirror_mod: Capture,
          feishu_message_mirror_outbox: Capture,
          lark_message_record_mod: Capture,
          lark_message_record_outbox: Capture,
          provider_app_store_mod: AppStore,
          lark_audience_mod: SalixIM.LarkAudience
        ],
        do: SystemsRuntime.Test.put_env(:salix_im, key, value)

    Repo.query!(
      "WITH _b AS (DELETE FROM lark_suite_triage_batches), _c AS (DELETE FROM lark_suite_triage_chats) DELETE FROM lark_suite_triage_sources"
    )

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

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router["agent_id"],
      "billing_owner" => %{"salix_tenant_id" => tenant_id},
      "project_kind" => Map.get(ctx, :kind, "privacy")
    })

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    provider = ctx.provider

    connect = %{
      "provider" => provider,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => "con_#{provider}_#{suffix}",
      "app_id" => "cli_#{provider}_#{suffix}",
      "app_name" => "PrivacyBot",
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

    # A triage source and chat that a standard Group would feed.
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
        chat_id: @chat_a,
        chat_name: "Privacy A"
      })

    %{group_id: group_id, connect: connect, router: router}
  end

  # ---- events ----

  defp message(message_id, chat_id, opts) do
    %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => "ev_" <> message_id,
        "event_type" => "im.message.receive_v1",
        "tenant_key" => @tenant_key,
        "token" => @token
      },
      "event" => %{
        "sender" => %{
          "sender_id" => %{"open_id" => Keyword.get(opts, :sender, @human)},
          "sender_type" => "user",
          "tenant_key" => Keyword.get(opts, :sender_tenant, @tenant_key)
        },
        "message" =>
          %{
            "message_id" => message_id,
            "chat_id" => chat_id,
            "chat_type" => Keyword.get(opts, :chat_type, "group"),
            "message_type" => "text",
            "create_time" => "1795080000000",
            "content" => Jason.encode!(%{"text" => Keyword.get(opts, :text, "hello")}),
            "mentions" => Keyword.get(opts, :mentions, [])
          }
          |> then(&if(opts[:parent], do: Map.put(&1, "parent_id", opts[:parent]), else: &1))
      }
    }
  end

  defp mention(message_id, chat_id, text \\ "help"),
    do:
      message(message_id, chat_id,
        text: "@_user_1 " <> text,
        mentions: [%{"key" => "@_user_1", "id" => %{"open_id" => @bot}, "name" => "PrivacyBot"}]
      )

  defp p2p(message_id, chat_id, opts \\ []),
    do: message(message_id, chat_id, Keyword.put(opts, :chat_type, "p2p"))

  defp left(event_id, chat_id, event_type \\ "im.chat.member.bot.deleted_v1"),
    do: %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => event_id,
        "event_type" => event_type,
        "tenant_key" => @tenant_key,
        "token" => @token
      },
      "event" => %{"chat_id" => chat_id, "operator_id" => %{"open_id" => @human}}
    }

  defp recall(message_id, chat_id),
    do: %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => "ev_recall_" <> message_id,
        "event_type" => "im.message.recalled_v1",
        "tenant_key" => @tenant_key,
        "token" => @token
      },
      "event" => %{"message_id" => message_id, "chat_id" => chat_id}
    }

  defp socket("feishu", connect, env), do: ProviderHTTP.handle_feishu_socket_event(connect, env)
  defp socket("lark", connect, env), do: LarkInbound.handle_socket_event(connect, env)

  defp request_url("feishu", connect, env) do
    connect
    |> Map.put("events", "webhook")
    |> ProviderHTTP.handle_feishu_event(env, [], Jason.encode!(env))
  end

  defp request_url("lark", connect, env),
    do:
      LarkInbound.handle_event(Map.put(connect, "events", "webhook"), env, [], Jason.encode!(env))

  # ---- what an event left behind ----

  defp binding(connect, chat_id),
    do: PrivacyCftBindings.get(connect["group_id"], connect["connect_id"], chat_id)

  defp task_texts(group_id, conversation_id) do
    {:ok, messages} =
      Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 100)

    for %{"actor_type" => "provider_user"} = message <- messages,
        %{"type" => "text", "text" => text} <- List.wrap(message["content"]),
        do: text
  end

  defp router_messages(group_id) do
    {:ok, conversation} = RouterConversationInput.ensure(group_id)

    {:ok, messages} =
      Conversations.list_group_conversation_messages(
        group_id,
        conversation["conversation_id"],
        limit: 100
      )

    Enum.filter(messages, &is_map(&1["agent_input"]))
  end

  # Receipts, observations, thread marks and thread bindings of a connect all
  # live under `ctl/im_*`; the connect record itself is the only one there.
  defp kept_im_keys(connect) do
    {:ok, objects} = SalixStore.S3.list_all("ctl/im_")

    objects
    |> Enum.map(& &1.key)
    |> Enum.reject(&(&1 == Keys.ctl_im_connect(connect["group_id"], connect["connect_id"])))
  end

  # Answered, so the platform does not send the event again.
  defp answered?({:ok, _answer}), do: true
  defp answered?({:error, {:ignored, _reason}}), do: true
  defp answered?(_failed), do: false

  defp triaged? do
    Repo.query!("SELECT count(*) FROM lark_suite_triage_batches").rows != [[0]]
  end

  for provider <- ~w(feishu lark) do
    @tag provider: provider
    test "#{provider}: each chat gets its own Worker and Task, and nothing else is kept", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_a1", @chat_a, "first in A"))
      assert {:ok, _} = request_url(provider, connect, mention("om_b1", @chat_b, "first in B"))
      assert {:ok, _} = request_url(provider, connect, mention("om_a2", @chat_a, "second in A"))
      # A reply to the bot's own message needs no mention.
      assert {:ok, _} =
               socket(provider, connect, message("om_a3", @chat_a, parent: "om_bot_said"))

      # A redelivered message is one message.
      assert {:ok, _} = socket(provider, connect, mention("om_a1", @chat_a, "first in A"))

      assert {:ok, a} = binding(connect, @chat_a)
      assert {:ok, b} = binding(connect, @chat_b)
      assert a["status"] == "active" and b["status"] == "active"
      assert a["external"] == false and b["external"] == false
      assert a["worker_agent_id"] != b["worker_agent_id"]
      assert a["conversation_id"] != b["conversation_id"]

      assert task_texts(group_id, a["conversation_id"]) == ["first in A", "second in A", "hello"]
      assert task_texts(group_id, b["conversation_id"]) == ["first in B"]

      {:ok, worker} = SalixAgent.Control.get_record(a["worker_agent_id"])
      assert worker["purpose"] == SalixAgent.PrivacyCftPolicy.purpose()
      assert worker["hidden"] == true
      refute SalixAgent.Control.archived?(worker)

      assert {:ok, %{"chat_id" => @chat_a, "external" => false}} =
               PrivacyCftBindings.worker_scope(a["worker_agent_id"])

      # The Task is that chat's alone: the Router is in it in name only.
      {:ok, task} = Conversations.get_group_conversation_record(group_id, a["conversation_id"])
      assert Conversations.privacy_task?(task)

      {:ok, %{"participants" => participants}} =
        Conversations.list_group_conversation_participants(group_id, a["conversation_id"])

      delegator = Enum.find(participants, &(&1["role_label"] == "delegator"))
      assert delegator["notification_filter"] == %{"messages" => "none", "statuses" => "none"}

      # Ambient talk, a reply to someone else and a recall are for nobody.
      assert answered?(socket(provider, connect, message("om_a4", @chat_a, text: "chatting")))

      assert answered?(
               request_url(provider, connect, message("om_a5", @chat_a, parent: "om_someone"))
             )

      assert answered?(socket(provider, connect, recall("om_a1", @chat_a)))
      assert task_texts(group_id, a["conversation_id"]) == ["first in A", "second in A", "hello"]
      assert binding(connect, "oc_never_mentioned") == :none

      # Nothing reached the Router, the mirror, the record, triage or the
      # connect's observations, receipts and thread marks.
      assert router_messages(group_id) == []
      refute_received {:mirror, _kind, _row}
      refute triaged?()
      assert kept_im_keys(connect) == []
    end

    @tag provider: provider
    test "#{provider}: an external or unreadable chat is external; a home p2p is internal",
         ctx do
      %{connect: connect} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_x1", @chat_ext))
      assert {:ok, _} = socket(provider, connect, mention("om_u1", @chat_unknown))
      assert {:ok, _} = socket(provider, connect, p2p("om_p1", "oc_p2p_home"))

      assert {:ok, _} =
               socket(provider, connect, p2p("om_p2", "oc_p2p_guest", sender_tenant: "tk_other"))

      assert {:ok, %{"external" => true} = ext} = binding(connect, @chat_ext)
      assert {:ok, %{"external" => true}} = binding(connect, @chat_unknown)
      assert {:ok, %{"external" => false}} = binding(connect, "oc_p2p_home")
      assert {:ok, %{"external" => true}} = binding(connect, "oc_p2p_guest")

      assert {:ok, %{"external" => true}} =
               PrivacyCftBindings.worker_scope(ext["worker_agent_id"])
    end

    @tag provider: provider
    test "#{provider}: a Worker's scope names its chat type, and an older scope gets it on the next message",
         ctx do
      %{connect: connect} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, p2p("om_t1", "oc_p2p_home"))
      assert {:ok, _} = socket(provider, connect, mention("om_t2", @chat_a))
      assert {:ok, private} = binding(connect, "oc_p2p_home")
      assert {:ok, group} = binding(connect, @chat_a)

      assert {:ok, %{"chat_type" => "p2p", "external" => false}} =
               PrivacyCftBindings.worker_scope(private["worker_agent_id"])

      assert {:ok, %{"chat_type" => "group"}} =
               PrivacyCftBindings.worker_scope(group["worker_agent_id"])

      # Scopes written before they carried a chat type.
      for {binding, chat} <- [{private, "oc_p2p_home"}, {group, @chat_a}] do
        {:ok, scope} = PrivacyCftBindings.worker_scope(binding["worker_agent_id"])

        {:ok, _} =
          PrivacyCftBindings.put_worker_scope(
            binding["worker_agent_id"],
            Map.delete(scope, "chat_type")
          )

        assert {:ok, old} = PrivacyCftBindings.worker_scope(binding["worker_agent_id"])
        refute Map.has_key?(old, "chat_type")
        assert old["chat_id"] == chat
      end

      assert {:ok, _} = socket(provider, connect, p2p("om_t3", "oc_p2p_home"))
      assert {:ok, _} = request_url(provider, connect, mention("om_t4", @chat_a))

      assert {:ok, %{"chat_type" => "p2p", "external" => false, "chat_id" => "oc_p2p_home"}} =
               PrivacyCftBindings.worker_scope(private["worker_agent_id"])

      assert {:ok, %{"chat_type" => "group", "chat_id" => @chat_a}} =
               PrivacyCftBindings.worker_scope(group["worker_agent_id"])

      # The same Worker and Task go on.
      assert {:ok, %{"worker_agent_id" => same}} = binding(connect, "oc_p2p_home")
      assert same == private["worker_agent_id"]
    end

    @tag provider: provider
    test "#{provider}: leaving a chat forgets it; coming back starts afresh", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      for {event_type, deliver} <- [
            {"im.chat.member.bot.deleted_v1", &socket/3},
            {"im.chat.disbanded_v1", &request_url/3}
          ] do
        assert {:ok, _} = socket(provider, connect, mention("om_before_" <> event_type, @chat_a))
        assert {:ok, before} = binding(connect, @chat_a)

        assert {:ok, _} =
                 deliver.(provider, connect, left("ev_" <> event_type, @chat_a, event_type))

        assert binding(connect, @chat_a) == :none
        assert PrivacyCftBindings.worker_scope(before["worker_agent_id"]) == :none
        {:ok, worker} = SalixAgent.Control.get_record(before["worker_agent_id"])
        assert SalixAgent.Control.archived?(worker)

        refute match?(
                 {:ok, _},
                 Conversations.get_group_conversation_record(group_id, before["conversation_id"])
               )

        # Leaving again is nothing new.
        assert answered?(deliver.(provider, connect, left("ev_again_" <> event_type, @chat_a)))

        assert {:ok, _} = socket(provider, connect, mention("om_after_" <> event_type, @chat_a))
        assert {:ok, again} = binding(connect, @chat_a)
        assert again["worker_agent_id"] != before["worker_agent_id"]
        assert again["conversation_id"] != before["conversation_id"]
        assert task_texts(group_id, again["conversation_id"]) == ["help"]

        assert :ok = PrivacyCftRouter.retire(again)
      end
    end

    @tag provider: provider
    test "#{provider}: an idle chat is retired by the sweep", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_idle", @chat_a))
      assert {:ok, _} = socket(provider, connect, mention("om_busy", @chat_b))
      assert {:ok, idle} = binding(connect, @chat_a)

      {:ok, _} =
        PrivacyCftBindings.update(group_id, connect["connect_id"], @chat_a, fn current ->
          Map.put(current, "last_active_at", 1)
        end)

      assert :ok = PrivacyCftRouter.sweep(group_id)

      assert binding(connect, @chat_a) == :none
      assert {:ok, %{"status" => "active"}} = binding(connect, @chat_b)
      {:ok, worker} = SalixAgent.Control.get_record(idle["worker_agent_id"])
      assert SalixAgent.Control.archived?(worker)
    end

    @tag provider: provider
    test "#{provider}: the long connection reads no history back", ctx do
      %{connect: connect} = ctx

      assert 0 =
               SalixIM.LarkSocket.CatchUp.run(connect, 0, fn _connect, _env ->
                 flunk("a privacy connect replays nothing")
               end)

      refute_received {:open_api, _method, _path, _body}
    end

    @tag provider: provider, kind: "cxo"
    test "#{provider}: a cxo Group's message never goes to a privacy Worker", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      # The sender is not on the cxo Group's whitelist (`LarkSuiteInboundGateTest`).
      assert {:observe_only, :not_in_inbound_whitelist} =
               SalixIM.LarkSuiteInboundGate.admit(provider, connect, mention("om_c", @chat_a))

      assert {:ok, _} = socket(provider, connect, mention("om_c", @chat_a))
      assert binding(connect, @chat_a) == :none
      assert router_messages(group_id) == []
    end
  end

  defp drain_search do
    Enum.reduce_while(1..50, 0, fn _, count ->
      case SalixStore.ConversationSearch.claim_one("privacy-test", 30_000) do
        {:ok, claim} when is_map(claim) ->
          :ok = SalixIM.ConversationSearchProjection.process_claim(claim)
          _ = SalixStore.ConversationSearch.complete(claim)
          {:cont, count + 1}

        _none ->
          {:halt, count}
      end
    end)
  end

  defp diagnostics do
    receive do
      {:diag, diagnostic} -> [diagnostic | diagnostics()]
    after
      0 -> []
    end
  end

  defp capture_diagnostics do
    me = SystemsRuntime.Proc.self()

    SystemsRuntime.Test.put_env(
      :salix_im,
      :diagnostic_sink,
      &SystemsRuntime.Proc.send(me, {:diag, &1})
    )
  end

  for provider <- ~w(feishu lark) do
    @tag provider: provider
    test "#{provider}: a privacy chat's Task is never indexed or found by another Swarm", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_s1", @chat_a, "zebraquartz secret"))
      assert {:ok, a} = binding(connect, @chat_a)
      drain_search()

      assert {:ok, []} = SalixStore.ConversationSearch.search(group_id, "zebraquartz", [])
      assert {:ok, []} = Conversations.search_group_tasks(group_id, "zebraquartz")

      # A Swarm of the same tenant granted search over the privacy Group.
      caller = Ids.new_group_id(connect["tenant_id"])

      SalixAgent.TestSupport.create_control_group!(caller, %{
        "name" => "Dept",
        "search_group_ids" => [group_id]
      })

      assert {:ok, %{"hits" => []}} =
               SalixIM.GroupConversationSearch.search(caller, %{"query" => "zebraquartz"})

      hit_id =
        SalixIM.GroupConversationSearch.encode_hit_id(%{
          "k" => "conversation",
          "g" => group_id,
          "c" => a["conversation_id"]
        })

      refute match?({:ok, _}, SalixIM.GroupConversationSearch.read(caller, %{"hit_id" => hit_id}))
    end

    @tag provider: provider
    test "#{provider}: diagnostics keep no chat or message, and ambient talk none at all", ctx do
      %{connect: connect} = ctx
      provider = connect["provider"]
      capture_diagnostics()

      assert answered?(socket(provider, connect, message("om_amb", @chat_a, text: "chatting")))
      assert diagnostics() == []

      assert {:ok, _} = socket(provider, connect, mention("om_m1", @chat_a))
      assert [diagnostic | _] = diagnostics()
      assert diagnostic.connect_id == connect["connect_id"]

      for key <- ~w(chat_id chat_type message_id thread_id source_message_id provider_event_id
                    reply_message_id correlation_id request_id)a,
          do: refute(Map.has_key?(diagnostic, key), "#{key}: #{inspect(diagnostic)}")
    end

    @tag provider: provider
    test "#{provider}: the bot added again after a lost leave event starts afresh", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_l1", @chat_a, "before removal"))
      assert {:ok, before} = binding(connect, @chat_a)

      added = left("ev_added", @chat_a, "im.chat.member.bot.added_v1")
      assert answered?(socket(provider, connect, added))
      assert binding(connect, @chat_a) == :none

      assert {:ok, _} = socket(provider, connect, mention("om_l2", @chat_a, "after re-add"))
      assert {:ok, again} = binding(connect, @chat_a)
      assert again["worker_agent_id"] != before["worker_agent_id"]
      assert again["conversation_id"] != before["conversation_id"]
      assert task_texts(group_id, again["conversation_id"]) == ["after re-add"]
    end

    @tag provider: provider
    test "#{provider}: a late or repeated membership event leaves the current chat alone", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      timed = fn event_id, event_type, create_time ->
        left(event_id, @chat_a, event_type)
        |> put_in(["header", "create_time"], create_time)
      end

      assert {:ok, _} = socket(provider, connect, mention("om_k1", @chat_a, "current"))
      assert {:ok, current} = binding(connect, @chat_a)
      before = current["created_at"] - 1

      # From before the binding was made: a string or an integer time.
      for {event_type, create_time} <- [
            {"im.chat.member.bot.added_v1", Integer.to_string(before)},
            {"im.chat.member.bot.deleted_v1", before},
            {"im.chat.disbanded_v1", Integer.to_string(before)}
          ] do
        assert answered?(
                 socket(
                   provider,
                   connect,
                   timed.("ev_old_" <> event_type, event_type, create_time)
                 )
               )

        assert {:ok, ^current} = binding(connect, @chat_a)
      end

      assert task_texts(group_id, current["conversation_id"]) == ["current"]

      # At or after the binding was made, it retires.
      assert {:ok, _} =
               socket(
                 provider,
                 connect,
                 timed.(
                   "ev_new_deleted",
                   "im.chat.member.bot.deleted_v1",
                   Integer.to_string(current["created_at"])
                 )
               )

      assert binding(connect, @chat_a) == :none

      # Without a readable time, it retires too.
      assert {:ok, _} = socket(provider, connect, mention("om_k2", @chat_a, "again"))

      assert {:ok, _} =
               socket(
                 provider,
                 connect,
                 timed.("ev_bad_time", "im.chat.disbanded_v1", "not a time")
               )

      assert binding(connect, @chat_a) == :none
    end

    @tag provider: provider
    test "#{provider}: an internal group that turns external is forgotten and loses /org", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_e1", @chat_a, "internal"))
      assert {:ok, %{"external" => false} = internal} = binding(connect, @chat_a)

      # A failed read keeps the last answer.
      SystemsRuntime.PersistentTerm.put({API, :chat_a}, :unreadable)
      assert {:ok, _} = socket(provider, connect, mention("om_e2", @chat_a, "still internal"))
      assert {:ok, %{"external" => false, "nonce" => nonce}} = binding(connect, @chat_a)
      assert nonce == internal["nonce"]

      SystemsRuntime.PersistentTerm.put({API, :chat_a}, :external)
      assert {:ok, _} = socket(provider, connect, mention("om_e3", @chat_a, "now external"))
      assert {:ok, %{"external" => true} = external} = binding(connect, @chat_a)
      assert external["worker_agent_id"] != internal["worker_agent_id"]
      assert task_texts(group_id, external["conversation_id"]) == ["now external"]

      assert {:ok, %{"external" => true}} =
               PrivacyCftBindings.worker_scope(external["worker_agent_id"])

      {:ok, old} = SalixAgent.Control.get_record(internal["worker_agent_id"])
      assert SalixAgent.Control.archived?(old)
    end

    @tag provider: provider
    test "#{provider}: the sweep keeps a chat that became active after it read the page", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_t1", @chat_a, "old"))

      {:ok, _} =
        PrivacyCftBindings.update(group_id, connect["connect_id"], @chat_a, fn current ->
          Map.put(current, "last_active_at", 1)
        end)

      # What the sweep read, then a message before it retires.
      {:ok, [snapshot], _next} = PrivacyCftBindings.page(group_id)
      assert {:ok, _} = socket(provider, connect, mention("om_t2", @chat_a, "fresh"))

      cutoff = SystemsClock.system_time(:millisecond) - 7 * 24 * 60 * 60 * 1000
      assert {:error, :active} = PrivacyCftRouter.retire(snapshot, idle_before: cutoff)
      assert {:ok, %{"status" => "active"} = kept} = binding(connect, @chat_a)
      assert task_texts(group_id, kept["conversation_id"]) == ["old", "fresh"]
    end

    @tag provider: provider
    test "#{provider}: first messages of one chat at once make one Worker and one Task", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      results =
        1..4
        |> Enum.map(fn i ->
          SystemsRuntime.Task.async(fn ->
            socket(provider, connect, mention("om_c#{i}", @chat_b, "c#{i}"))
          end)
        end)
        |> Enum.map(&SystemsRuntime.Task.await(&1, :infinity))

      assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
      assert {:ok, %{"status" => "active"} = b} = binding(connect, @chat_b)
      assert Enum.sort(task_texts(group_id, b["conversation_id"])) == ~w(c1 c2 c3 c4)
      assert {:ok, [_one]} = SalixStore.S3.list_all("ctl/privacy_cft_workers/")
    end

    @tag provider: provider
    test "#{provider}: the Router writes nothing into a privacy chat's Task", ctx do
      %{connect: connect, group_id: group_id, router: router} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_r1", @chat_a))
      assert {:ok, a} = binding(connect, @chat_a)

      {:ok, %{"participants" => participants}} =
        Conversations.list_group_conversation_participants(group_id, a["conversation_id"])

      delegator = Enum.find(participants, &(&1["role_label"] == "delegator"))
      assert delegator["agent_id"] == router["agent_id"]

      assert {:error, {:forbidden, _}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 group_id,
                 a["conversation_id"],
                 %{
                   "kind" => "message",
                   "participant_id" => delegator["participant_id"],
                   "actor_type" => "agent",
                   "agent_id" => router["agent_id"],
                   "content" => [%{"type" => "text", "text" => "from the Router"}],
                   "idempotency_key" => "router-write"
                 }
               )
    end
  end

  # ---- the external chats of an ordinary Group ----

  defp router_texts(group_id), do: group_id |> router_messages() |> inspect(limit: :infinity)

  # A thread of `chat_id` the Router handed to a Task of its own.
  defp bound_thread(ctx, chat_id, thread_id) do
    %{connect: connect, group_id: group_id, router: router} = ctx
    task = Ids.new_conversation_id()

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(connect["tenant_id"], group_id, %{
        "name" => "Worker",
        "role" => "worker"
      })

    {:ok, _created} =
      SalixIM.TaskConversationInput.create_with_id(
        group_id,
        task,
        router["agent_id"],
        worker["agent_id"],
        %{
          "title" => "Order 20261",
          "content" => "look into it",
          "schedule" => %{"schedule_id" => nil, "command" => "look into it"},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "agent",
            "agent_id" => router["agent_id"],
            "content" => "look into it"
          }
        }
      )

    key =
      if connect["provider"] == "feishu",
        do: &Keys.ctl_im_feishu_thread_binding/4,
        else: &Keys.ctl_im_lark_thread_binding/4

    {:ok, _bound} =
      CasRecord.create(key.(group_id, connect["connect_id"], chat_id, thread_id), %{
        "version" => 1,
        "binding_status" => "active",
        "provider" => connect["provider"],
        "group_id" => group_id,
        "connect_id" => connect["connect_id"],
        "chat_id" => chat_id,
        "thread_id" => thread_id,
        "reply_message_id" => "om_root",
        "conversation_id" => task,
        "created_at" => 1,
        "updated_at" => 1
      })

    task
  end

  defp deliver_answer(group_id, conversation_id, text) do
    {:ok, task} = Conversations.get_group_conversation_record(group_id, conversation_id)

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, conversation_id)

    chat = Enum.find(participants, &(&1["actor_type"] == "provider"))
    worker = Enum.find(participants, &(&1["role_label"] == "worker"))

    message = %{
      "message_id" =>
        "msg_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      "seq" => 9,
      "participant_id" => worker["participant_id"],
      "actor_type" => "agent",
      "agent_id" => worker["agent_id"],
      "content" => [%{"type" => "text", "text" => text}],
      "metadata" => %{},
      "created_at" => 1
    }

    task
    |> SalixIM.ConversationMessage.delivery_record(message, chat, 1)
    |> Map.put("participant_actor_type", "provider")
    |> Map.put("participant_provider", chat["provider"])
    |> SalixIM.ConversationDelivery.deliver()
  end

  defp sent_texts do
    receive do
      {:open_api, "POST", ["im", "v1", "messages" | _], body} -> [inspect(body) | sent_texts()]
      {:open_api, _method, _path, _body} -> sent_texts()
    after
      0 -> []
    end
  end

  for provider <- ~w(feishu lark) do
    @tag provider: provider, kind: "standard"
    test "#{provider}: an ordinary Group's external chats never reach its Router", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_s1", @chat_ext, "order 7781 of A"))

      assert {:ok, _} =
               request_url(provider, connect, mention("om_s2", @chat_unknown, "order 7781 of B"))

      assert {:ok, _} =
               socket(
                 provider,
                 connect,
                 p2p("om_s3", "oc_p2p_guest", sender_tenant: "tk_other", text: "guest asks")
               )

      # A redelivered message is one message.
      _ = socket(provider, connect, mention("om_s1", @chat_ext, "order 7781 of A"))

      bindings =
        for chat <- [@chat_ext, @chat_unknown, "oc_p2p_guest"] do
          assert {:ok, %{"status" => "active", "external" => true} = b} = binding(connect, chat)
          b
        end

      assert length(Enum.uniq_by(bindings, & &1["worker_agent_id"])) == 3

      for {b, said} <- Enum.zip(bindings, ["order 7781 of A", "order 7781 of B", "guest asks"]) do
        assert [seen] = task_texts(group_id, b["conversation_id"])
        assert seen =~ said
      end

      assert router_messages(group_id) == []
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: an ordinary Group's internal chats still reach its Router", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_i1", @chat_b, "from our group"))
      assert {:ok, _} = socket(provider, connect, p2p("om_i2", "oc_p2p_home", text: "from a DM"))

      assert binding(connect, @chat_b) == :none
      assert binding(connect, "oc_p2p_home") == :none
      assert router_texts(group_id) =~ "from our group"
      assert router_texts(group_id) =~ "from a DM"
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: trusted_internal_chat_ids and trusted_external_user_ids reach the Router while untrusted stay isolated",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      {:ok, updated} =
        SalixStore.CasRecord.update(
          SalixStore.Keys.ctl_im_connect(group_id, connect["connect_id"]),
          fn rec ->
            rec
            |> Map.put("trusted_internal_chat_ids", [@chat_ext])
            |> Map.put("trusted_external_user_ids", ["ou_trusted_guest"])
          end
        )

      # Exempted external group reaches Router and passes GroupTriage.LarkSuite.external_chat?/3.
      assert {:ok, _} = socket(provider, updated, mention("om_ex1", @chat_ext, "trusted group"))
      assert binding(updated, @chat_ext) == :none
      assert router_texts(group_id) =~ "trusted group"

      batch = %{
        id: "lgt_1",
        provider: provider,
        chat_id: @chat_ext,
        router_agent_id: "agt_router"
      }

      refute SalixIM.GroupTriage.LarkSuite.external_chat?(batch, updated,
               provider_call: fn _, _, _, "get_chat", _ -> {:ok, %{"external" => true}} end
             )

      assert SalixIM.GroupTriage.LarkSuite.external_chat?(batch, connect,
               provider_call: fn _, _, _, "get_chat", _ -> {:ok, %{"external" => true}} end
             )

      # Exempted external p2p user reaches Router; untrusted external p2p stays isolated.
      assert {:ok, _} =
               socket(
                 provider,
                 updated,
                 p2p("om_ex2", "oc_p2p_trusted",
                   sender: "ou_trusted_guest",
                   sender_tenant: "tk_other",
                   text: "trusted partner dm"
                 )
               )

      assert binding(updated, "oc_p2p_trusted") == :none
      assert router_texts(group_id) =~ "trusted partner dm"

      assert {:ok, _} =
               socket(
                 provider,
                 updated,
                 p2p("om_ex3", "oc_p2p_untrusted",
                   sender: "ou_untrusted_guest",
                   sender_tenant: "tk_other",
                   text: "untrusted stranger dm"
                 )
               )

      assert {:ok, %{"external" => true}} = binding(updated, "oc_p2p_untrusted")

      # Revoking exemptions immediately re-isolates the next message.
      {:ok, revoked} =
        SalixStore.CasRecord.update(
          SalixStore.Keys.ctl_im_connect(group_id, connect["connect_id"]),
          fn rec ->
            rec
            |> Map.put("trusted_internal_chat_ids", [])
            |> Map.put("trusted_external_user_ids", [])
          end
        )

      assert {:ok, _} = socket(provider, revoked, mention("om_ex4", @chat_ext, "after revoke"))
      assert {:ok, %{"external" => true}} = binding(revoked, @chat_ext)

      assert {:ok, _} =
               socket(
                 provider,
                 revoked,
                 p2p("om_ex5", "oc_p2p_trusted",
                   sender: "ou_trusted_guest",
                   sender_tenant: "tk_other",
                   text: "after user revoke"
                 )
               )

      assert {:ok, %{"external" => true}} = binding(revoked, "oc_p2p_trusted")
    end

    @tag provider: provider
    test "#{provider}: privacy project ignores trusted_internal_chat_ids and trusted_external_user_ids",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      {:ok, exempted} =
        SalixStore.CasRecord.update(
          SalixStore.Keys.ctl_im_connect(group_id, connect["connect_id"]),
          fn rec ->
            rec
            |> Map.put("trusted_internal_chat_ids", [@chat_ext])
            |> Map.put("trusted_external_user_ids", ["ou_trusted_guest"])
          end
        )

      assert {:ok, _} = socket(provider, exempted, mention("om_priv1", @chat_ext, "ext group"))
      assert {:ok, %{"external" => true}} = binding(exempted, @chat_ext)

      assert {:ok, _} =
               socket(
                 provider,
                 exempted,
                 p2p("om_priv2", "oc_p2p_priv_guest",
                   sender: "ou_trusted_guest",
                   sender_tenant: "tk_other",
                   text: "ext dm"
                 )
               )

      assert {:ok, %{"external" => true}} = binding(exempted, "oc_p2p_priv_guest")
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: a control command of an external chat does not run", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      command = "<salix-command>status</salix-command>"

      assert {:ok, :queued} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 group_id,
                 command,
                 %{
                   "provider" => provider,
                   "connect_id" => connect["connect_id"],
                   "chat_id" => @chat_ext,
                   "chat_type" => "group",
                   "message_id" => "om_cmd",
                   "sender_open_id" => @human
                 },
                 "im_provider:cmd",
                 command_text: command,
                 trusted_source_text: command
               )

      assert {:ok, b} = binding(connect, @chat_ext)
      assert task_texts(group_id, b["conversation_id"]) == [command]
      assert sent_texts() == []
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: a chat that turns external leaves the Router; the bot leaving forgets it",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_t1", @chat_a, "while internal"))
      assert router_texts(group_id) =~ "while internal"

      SystemsRuntime.PersistentTerm.put({API, :chat_a}, :external)
      assert {:ok, _} = socket(provider, connect, mention("om_t2", @chat_a, "now with guests"))

      refute router_texts(group_id) =~ "now with guests"
      assert {:ok, b} = binding(connect, @chat_a)
      assert [seen] = task_texts(group_id, b["conversation_id"])
      assert seen =~ "now with guests"

      _ = socket(provider, connect, left("ev_left", @chat_a))
      assert binding(connect, @chat_a) == :none
      assert PrivacyCftBindings.worker_scope(b["worker_agent_id"]) == :none
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: the bot joining an external chat asks nobody for a welcome", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      metadata = %{
        "provider" => provider,
        "connect_id" => connect["connect_id"],
        "chat_id" => @chat_ext,
        "chat_type" => "group",
        "event_type" => SalixIM.LarkChatJoin.event_type()
      }

      assert {:error, {:ignored, :external_chat}} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 group_id,
                 "the bot joined",
                 metadata,
                 "im_provider:join"
               )

      assert binding(connect, @chat_ext) == :none
      assert router_messages(group_id) == []
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: an answer leaves only while its Task is the chat's binding", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_d1", @chat_ext))
      assert {:ok, b} = binding(connect, @chat_ext)

      _ = sent_texts()
      assert {:ok, _receipt} = deliver_answer(group_id, b["conversation_id"], "bound answer")
      assert Enum.any?(sent_texts(), &(&1 =~ "bound answer"))

      # The binding is replaced while the answer waits for its retry.
      {:ok, _} =
        PrivacyCftBindings.update(group_id, connect["connect_id"], @chat_ext, fn current ->
          Map.put(current, "conversation_id", "cnv1_replaced")
        end)

      assert {:error, :chat_binding_retired, false} =
               deliver_answer(group_id, b["conversation_id"], "late answer")

      assert sent_texts() == []
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: a thread handed to a Task is closed both ways while its chat is not inside",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]
      task = bound_thread(ctx, @chat_a, "omt_1")
      in_thread = &put_in(&1, ["event", "message", "thread_id"], "omt_1")

      assert {:ok, _} = socket(provider, connect, in_thread.(mention("om_b1", @chat_a, "inside")))
      assert [seen] = task_texts(group_id, task)
      assert seen =~ "inside"

      _ = sent_texts()
      assert {:ok, _receipt} = deliver_answer(group_id, task, "answer inside")
      assert Enum.any?(sent_texts(), &(&1 =~ "answer inside"))

      for {audience, n, refused} <- [
            {:external, 2, {:error, :external_chat, false}},
            {:unreadable, 3, {:error, :audience_unknown, true}}
          ] do
        SystemsRuntime.PersistentTerm.put({API, :chat_a}, audience)

        result =
          socket(provider, connect, in_thread.(mention("om_b#{n}", @chat_a, "from a guest")))

        assert answered?(result)
        assert task_texts(group_id, task) == [seen]
        assert router_messages(group_id) == []

        _ = sent_texts()
        assert refused == deliver_answer(group_id, task, "answer outside")
        assert sent_texts() == []
      end

      # Inside again, the thread is the Task's again.
      SystemsRuntime.PersistentTerm.put({API, :chat_a}, :internal)
      assert {:ok, _receipt} = deliver_answer(group_id, task, "answer again")
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: an AI colleague's and a personal connect's threads ask nothing of the chat",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      SystemsRuntime.PersistentTerm.put({API, :chat_a}, :external)

      assert {:error, :external_chat} = PrivacyCftRouter.shared_chat(connect, @chat_a)

      for personal <- [%{"owner_only" => true}, %{"managed_by" => "comma_product"}],
          do: assert(:ok = PrivacyCftRouter.shared_chat(Map.merge(connect, personal), @chat_a))

      {:ok, _} =
        CasRecord.update(Keys.ctl_group(group_id), &Map.put(&1, "operator", true))

      assert :ok = PrivacyCftRouter.shared_chat(connect, @chat_a)
    end

    @tag provider: provider, kind: "standard"
    test "#{provider}: the event of the bot joining an external chat is ignored, not failed",
         ctx do
      %{connect: connect, group_id: group_id} = ctx
      event = left("ev_join", @chat_ext, SalixIM.LarkChatJoin.event_type())

      assert {:ignored, :external_chat} =
               SalixIM.LarkChatJoin.enqueue(connect["provider"], connect, event)

      assert router_messages(group_id) == []
    end

    @tag provider: provider
    test "#{provider}: an internal chat's answer is held once the chat turned external", ctx do
      %{connect: connect, group_id: group_id} = ctx
      provider = connect["provider"]

      assert {:ok, _} = socket(provider, connect, mention("om_h1", @chat_a))
      assert {:ok, %{"external" => false} = b} = binding(connect, @chat_a)

      SystemsRuntime.PersistentTerm.put({API, :chat_a}, :external)
      _ = sent_texts()

      assert {:error, :external_chat, false} =
               deliver_answer(group_id, b["conversation_id"], "read from /org")

      assert sent_texts() == []
    end
  end

  @tag provider: "feishu"
  test "feishu: what the privacy bot sends marks no thread", ctx do
    %{connect: connect} = ctx

    assert {:ok, _sent} =
             SalixIM.Provider.Feishu.call(nil, connect, "feishu.send_text", %{
               "receive_id" => @chat_a,
               "receive_id_type" => "chat_id",
               "text" => "an answer"
             })

    refute_received {:mirror, _kind, _row}
    assert kept_im_keys(connect) == []
  end

  @tag provider: "lark"
  test "lark: what the privacy bot sends is not recorded and marks no thread", ctx do
    %{connect: connect} = ctx

    assert {:ok, _sent} =
             SalixIM.Provider.Lark.call(nil, connect, "lark.send_message", %{
               "chat_id" => @chat_a,
               "text" => "an answer"
             })

    refute_received {:mirror, _kind, _row}
    assert kept_im_keys(connect) == []
  end
end
