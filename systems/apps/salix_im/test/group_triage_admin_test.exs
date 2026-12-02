defmodule SalixIM.GroupTriageAdminTest do
  use SystemsClock.Case, async: false

  alias SalixIM.GroupTriage.Admin
  alias SalixStore.{CasRecord, Ids, Keys, Repo}

  setup do
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!(
      "TRUNCATE lark_suite_triage_sources, lark_suite_triage_chats, lark_suite_triage_batches"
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
end
