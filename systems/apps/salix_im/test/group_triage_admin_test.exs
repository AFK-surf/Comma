defmodule SalixIM.GroupTriageAdminTest do
  use SystemsClock.Case, async: false

  alias SalixIM.GroupTriage.Admin
  alias SalixStore.{CasRecord, Ids, Keys, Repo}

  setup do
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!(
      "WITH _b AS (DELETE FROM lark_suite_triage_batches), _c AS (DELETE FROM lark_suite_triage_chats) DELETE FROM lark_suite_triage_sources"
    )

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_id = "agt_router_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _group} =
      CasRecord.create(Keys.ctl_group(group_id), %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "name" => "研发部",
        "router_agent_id" => router_id,
        "router_conversation_id" => "cnv1_router_#{group_id}"
      })

    {:ok, tenant_id: tenant_id, group_id: group_id, router_id: router_id}
  end

  defp put_connect(group_id, tenant_id, connect_id, overrides) do
    connect =
      Map.merge(
        %{
          "provider" => "feishu",
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "connect_id" => connect_id,
          "app_id" => "cli_" <> connect_id,
          "app_name" => "Bot " <> connect_id,
          "app_secret" => "secret",
          "bot_open_id" => "ou_bot_" <> connect_id,
          "status" => "connected",
          "created_at" => 1,
          "updated_at" => 1
        },
        overrides
      )

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), connect)
    connect
  end

  test "overview excludes owner_only personal connects for both feishu and lark", ctx do
    put_connect(ctx.group_id, ctx.tenant_id, "con_feishu_team", %{"provider" => "feishu"})

    put_connect(ctx.group_id, ctx.tenant_id, "con_feishu_personal", %{
      "provider" => "feishu",
      "owner_only" => true
    })

    put_connect(ctx.group_id, ctx.tenant_id, "con_lark_team", %{"provider" => "lark"})

    put_connect(ctx.group_id, ctx.tenant_id, "con_lark_personal", %{
      "provider" => "lark",
      "owner_only" => true
    })

    assert {:ok, %{connects: connects}} =
             Admin.overview(%{tenant_id: ctx.tenant_id, group_id: ctx.group_id})

    ids = Enum.map(connects, & &1.connect_id) |> Enum.sort()
    assert ids == ["con_feishu_team", "con_lark_team"]
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: set_source refuses enabling a connect missing bot_open_id, but allows disabling",
         ctx do
      connect_id = "con_#{@provider}_nobot"

      put_connect(ctx.group_id, ctx.tenant_id, connect_id, %{
        "provider" => @provider,
        "bot_open_id" => ""
      })

      assert {:error, :bot_identity_missing} =
               Admin.set_source(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: connect_id,
                 enabled: true,
                 updated_by: "usr_admin"
               })

      assert {:ok, %{enabled: false}} =
               Admin.set_source(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: connect_id,
                 enabled: false,
                 updated_by: "usr_admin"
               })
    end
  end

  # Slack's Web API for the admin reads: the bot is in C0RD, not in C0OUT.
  defmodule SlackWeb do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      params = URI.decode_query(raw)

      body =
        case {conn.request_path, params["channel"]} do
          {"/api/conversations.info", "C0RD"} ->
            %{
              "ok" => true,
              "channel" => %{"id" => "C0RD", "name" => "platform", "is_member" => true}
            }

          {"/api/conversations.info", channel} when channel in ["C0TEAM", "C0VIP"] ->
            %{
              "ok" => true,
              "channel" => %{"id" => channel, "name" => channel, "is_member" => true}
            }

          {"/api/conversations.info", "C0OUT"} ->
            %{
              "ok" => true,
              "channel" => %{"id" => "C0OUT", "name" => "random", "is_member" => false}
            }

          {"/api/users.conversations", _} ->
            %{"ok" => true, "channels" => [%{"id" => "C0RD", "name" => "platform"}]}

          _other ->
            %{"ok" => false, "error" => "channel_not_found"}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  test "a Slack connect is served only on Slack group triage, with channels the bot is in",
       ctx do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
      DELETE FROM slack_group_triage_tenants;
    END $$;
    """)

    previous = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    port = SalixIM.TestSupport.BanditServer.start_plug!(SlackWeb)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)

    put_connect(ctx.group_id, ctx.tenant_id, "con_slack", %{
      "provider" => "slack",
      "bot_open_id" => nil,
      "bot_user_id" => "U0BOT",
      "bot_token" => "xoxb-test",
      "workspace_id" => "T0RD"
    })

    base = %{tenant_id: ctx.tenant_id, group_id: ctx.group_id}
    request = Map.put(base, :connect_id, "con_slack")

    assert {:ok, %{connects: [], slack_group_triage: false}} = Admin.overview(base)
    assert {:error, :not_found} = Admin.set_source(Map.put(request, :enabled, true))

    :ok = SalixStore.SlackGroupTriage.enable_tenant(ctx.tenant_id, %{})
    assert {:ok, %{enabled: true}} = Admin.set_source(Map.put(request, :enabled, true))

    assert {:ok, %{chats: [%{chat_id: "C0RD", chat_name: "platform"}]}} = Admin.chats(request)
    assert {:error, :not_found} = Admin.chats(Map.put(request, :chat_id, "C0OUT"))

    # A channel the bot is not in, or that does not exist, is not taken.
    assert {:ok, %{added: ["C0RD"], failed: failed}} =
             Admin.add_chats(
               Map.put(request, :chats, [
                 %{chat_id: "C0RD"},
                 %{chat_id: "C0OUT", chat_name: "random"},
                 %{chat_id: "C0GONE"}
               ])
             )

    assert Enum.sort(failed) == ["C0GONE", "C0OUT"]

    assert {:ok,
            %{
              slack_group_triage: true,
              connects: [
                %{
                  provider: "slack",
                  enabled: true,
                  chats: [%{chat_id: "C0RD", chat_name: "platform"}]
                }
              ]
            }} = Admin.overview(base)

    assert Repo.query!("SELECT count(*)::int FROM lark_suite_triage_chats").rows == [[0]]
  end

  test "a Telegram connect takes only its allowed groups and reports the bot's privacy mode",
       ctx do
    put_connect(ctx.group_id, ctx.tenant_id, "con_tg", %{
      "provider" => "telegram",
      "bot_open_id" => nil,
      "bot_user_id" => "900",
      "bot_token" => "123:abc",
      "can_read_all_group_messages" => false,
      "allowed_chat_ids" => ["-1001"]
    })

    request = %{tenant_id: ctx.tenant_id, group_id: ctx.group_id, connect_id: "con_tg"}

    for chat_id <- ["-1009", "oc_abc"] do
      assert {:error, :invalid_request} =
               Admin.add_chats(Map.put(request, :chats, [%{chat_id: chat_id, chat_name: "x"}]))
    end

    assert {:ok, %{added: ["-1001"]}} =
             Admin.add_chats(Map.put(request, :chats, [%{chat_id: "-1001", chat_name: "用户群"}]))

    assert {:ok, %{enabled: true}} =
             Admin.set_source(Map.merge(request, %{enabled: true, updated_by: "usr_1"}))

    assert {:ok, %{connects: [source]}} = Admin.overview(request)

    assert %{
             provider: "telegram",
             enabled: true,
             reads_all_messages: false,
             chats: [%{chat_id: "-1001", enabled: true}]
           } = source
  end

  test "a Comma-managed Telegram connect is not a triage source", ctx do
    put_connect(ctx.group_id, ctx.tenant_id, "con_tg_managed", %{
      "provider" => "telegram",
      "bot_open_id" => nil,
      "bot_user_id" => "901",
      "managed_by" => "comma_product"
    })

    request = %{tenant_id: ctx.tenant_id, group_id: ctx.group_id, connect_id: "con_tg_managed"}

    assert {:error, :not_found} =
             Admin.set_source(Map.merge(request, %{enabled: true, updated_by: "usr_1"}))

    assert {:error, :not_found} =
             Admin.add_chats(Map.put(request, :chats, [%{chat_id: "-1001", chat_name: "x"}]))
  end

  test "activity and reveal bind to router_agent_id so non-active routers never see active router batches",
       ctx do
    now = SystemsClock.utc_now()

    {:ok, :appended, batch_id} =
      SalixStore.GroupTriage.append_ambient_message(
        %{
          tenant_id: ctx.tenant_id,
          provider: "telegram",
          group_id: ctx.group_id,
          connect_id: "con_tg",
          router_agent_id: ctx.router_id,
          chat_id: "-1001",
          chat_name: "答疑群",
          thread_key: ""
        },
        %{message_id: "1", sender_id: "u1", sender_name: "A", text: "hi", sent_at_ms: 1},
        now: now
      )

    {:ok, [_]} =
      SalixStore.GroupTriage.claim_due_batches("w1", 8, now: DateTime.add(now, 5, :second))

    :ok =
      SalixStore.GroupTriage.complete_batch(
        batch_id,
        "w1",
        %{state: "applied", decision_kind: "reply", reply_text: "ok"},
        now: DateTime.add(now, 6, :second)
      )

    # Matching active router returns its batch and stamps router_agent_id.
    assert {:ok, %{router_agent_id: router_id, items: [%{id: ^batch_id}]}} =
             Admin.activity(%{
               tenant_id: ctx.tenant_id,
               group_id: ctx.group_id,
               router_agent_id: ctx.router_id
             })

    assert router_id == ctx.router_id

    # A different router in the same group gets empty activity and :not_found on reveal.
    assert {:ok, %{router_agent_id: ^router_id, items: [], next_cursor: nil}} =
             Admin.activity(%{
               tenant_id: ctx.tenant_id,
               group_id: ctx.group_id,
               router_agent_id: "agt_other_router"
             })

    assert {:error, :not_found} =
             Admin.reveal(%{
               tenant_id: ctx.tenant_id,
               group_id: ctx.group_id,
               router_agent_id: "agt_other_router",
               batch_id: batch_id
             })
  end

  test "set_source rejects stale router_agent_id and add_chats preserves invalid-format ids in failed",
       ctx do
    put_connect(ctx.group_id, ctx.tenant_id, "con_tg_mix", %{
      "provider" => "telegram",
      "bot_open_id" => nil,
      "bot_user_id" => "905",
      "bot_token" => "123:abc"
    })

    # Stale router during A->B handoff returns :router_changed instead of writing B.
    assert {:error, :router_changed} =
             Admin.set_source(%{
               tenant_id: ctx.tenant_id,
               group_id: ctx.group_id,
               router_agent_id: "agt_stale_router",
               connect_id: "con_tg_mix",
               enabled: true,
               updated_by: "usr_1"
             })

    # Mixed valid + invalid-format Telegram chat IDs report the invalid ID in `failed`.
    assert {:ok, %{added: ["-10010"], conflicts: [], failed: ["oc_not_tg"]}} =
             Admin.add_chats(%{
               tenant_id: ctx.tenant_id,
               group_id: ctx.group_id,
               router_agent_id: ctx.router_id,
               connect_id: "con_tg_mix",
               chats: [
                 %{chat_id: "-10010", chat_name: "正常群"},
                 %{chat_id: "oc_not_tg", chat_name: "错格式"}
               ],
               updated_by: "usr_1"
             })
  end

  defp put_group(tenant_id, name) do
    group_id = Ids.new_group_id(tenant_id)

    {:ok, _group} =
      CasRecord.create(Keys.ctl_group(group_id), %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "name" => name,
        "router_agent_id" => "agt_router_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "router_conversation_id" => "cnv1_router_#{group_id}"
      })

    group_id
  end

  defp serve_slack(ctx) do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
      DELETE FROM slack_group_triage_tenants;
    END $$;
    """)

    previous = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    port = SalixIM.TestSupport.BanditServer.start_plug!(SlackWeb)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)

    :ok = SalixStore.SlackGroupTriage.enable_tenant(ctx.tenant_id, %{})
  end

  defp triage_connect(group_id, tenant_id, connect_id, "slack") do
    put_connect(group_id, tenant_id, connect_id, %{
      "provider" => "slack",
      "bot_open_id" => nil,
      "bot_user_id" => "U0" <> String.upcase(connect_id),
      "bot_token" => "xoxb-" <> connect_id,
      "workspace_id" => "T0TEAM"
    })
  end

  defp triage_connect(group_id, tenant_id, connect_id, provider),
    do: put_connect(group_id, tenant_id, connect_id, %{"provider" => provider})

  # The predecessor watches both chats through `connect_id`, and one message
  # of each waits for evaluation.
  defp watch_chats(tenant_id, group_id, connect_id, provider, chat_ids) do
    request = %{tenant_id: tenant_id, group_id: group_id, connect_id: connect_id}

    assert {:ok, %{added: added, conflicts: []}} =
             Admin.add_chats(
               Map.put(request, :chats, Enum.map(chat_ids, &%{chat_id: &1, chat_name: &1}))
             )

    assert Enum.sort(added) == Enum.sort(chat_ids)

    assert {:ok, %{enabled: true}} =
             Admin.set_source(Map.merge(request, %{enabled: true, updated_by: "usr_admin"}))

    {:ok, group} = SalixIM.GroupDirectory.get_group(group_id, tenant_id)

    for {chat_id, n} <- Enum.with_index(chat_ids, 1) do
      {:ok, :appended, batch_id} =
        SalixIM.GroupTriage.store(provider).append_ambient_message(
          %{
            tenant_id: tenant_id,
            provider: provider,
            group_id: group_id,
            connect_id: connect_id,
            router_agent_id: group["router_agent_id"],
            chat_id: chat_id,
            chat_name: chat_id,
            thread_key: ""
          },
          %{
            message_id: "1700000000.00000#{n}",
            sender_id: "u1",
            sender_name: "A",
            text: "who owns the release?",
            sent_at_ms: 1_700_000_000_000 + n
          }
        )

      batch_id
    end
  end

  defp batch_states(provider, batch_ids) do
    table =
      if provider == "slack", do: "slack_group_triage_batches", else: "lark_suite_triage_batches"

    Repo.query!("SELECT state FROM #{table} WHERE id = ANY($1)", [batch_ids]).rows
    |> List.flatten()
  end

  for {provider, chat_ids} <- [{"slack", ~w(C0TEAM C0VIP)}, {"lark", ~w(oc_team oc_vip)}] do
    @provider provider
    @chat_ids chat_ids

    test "#{provider}: a Swarm archived with its chats watched leaves them to its successor",
         ctx do
      if @provider == "slack", do: serve_slack(ctx)
      triage_connect(ctx.group_id, ctx.tenant_id, "con_old", @provider)
      batch_ids = watch_chats(ctx.tenant_id, ctx.group_id, "con_old", @provider, @chat_ids)

      # Archiving: the admin disables the connect, then the archived Swarm's
      # connects are removed. Nobody turned its triage off.
      :ok = SalixIM.ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, "con_old")
      :ok = SalixIM.ProviderConnects.delete_group_im_connects(ctx.tenant_id, ctx.group_id)

      store = SalixIM.GroupTriage.store(@provider)

      for chat_id <- @chat_ids do
        assert :none = store.active_source_for_chat(ctx.tenant_id, @provider, "con_old", chat_id)
      end

      assert batch_states(@provider, batch_ids) == ["stale", "stale"]

      later = DateTime.add(SystemsClock.utc_now(), 60, :second)
      assert {:ok, []} = store.claim_due_batches("w1", 8, now: later)

      successor = put_group(ctx.tenant_id, "运营")
      triage_connect(successor, ctx.tenant_id, "con_new", @provider)

      assert {:ok, %{added: added, conflicts: []}} =
               Admin.add_chats(%{
                 tenant_id: ctx.tenant_id,
                 group_id: successor,
                 connect_id: "con_new",
                 chats: Enum.map(@chat_ids, &%{chat_id: &1, chat_name: &1})
               })

      assert Enum.sort(added) == Enum.sort(@chat_ids)
    end
  end

  test "a chat still held by a connect removed before its release is claimed at once", ctx do
    triage_connect(ctx.group_id, ctx.tenant_id, "con_old", "feishu")
    watch_chats(ctx.tenant_id, ctx.group_id, "con_old", "feishu", ["oc_team"])

    # Removed by a release that did not free its chats.
    {:ok, _deleted} =
      CasRecord.update(Keys.ctl_im_connect(ctx.group_id, "con_old"), fn connect ->
        Map.put(connect, "deleted_at", 2)
      end)

    successor = put_group(ctx.tenant_id, "运营")
    triage_connect(successor, ctx.tenant_id, "con_new", "feishu")

    assert {:ok, %{added: ["oc_team"], conflicts: []}} =
             Admin.add_chats(%{
               tenant_id: ctx.tenant_id,
               group_id: successor,
               connect_id: "con_new",
               chats: [%{chat_id: "oc_team", chat_name: "oc_team"}]
             })

    assert :none =
             SalixStore.GroupTriage.active_source_for_chat(
               ctx.tenant_id,
               "feishu",
               "con_old",
               "oc_team"
             )
  end
end
