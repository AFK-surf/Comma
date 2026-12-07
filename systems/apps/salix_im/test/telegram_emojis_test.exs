defmodule SalixIM.TelegramEmojisTest do
  @moduledoc """
  Telegram reactions, custom emojis, sticker sets, live chat metadata refresh,
  and inbound sticker formatting.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{Provider, ProviderHTTP, ProviderObservations}
  alias SalixIM.Provider.Telegram
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Keys}

  defmodule BotApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{requests: [], responses: %{}} end, name: __MODULE__)

    def respond(method, body),
      do: Agent.update(__MODULE__, &put_in(&1, [:responses, method], body))

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      method = conn.request_path |> String.split("/") |> List.last()
      decoded = if raw == "", do: %{}, else: Jason.decode!(raw)
      Agent.update(__MODULE__, &%{&1 | requests: [{method, decoded} | &1.requests]})

      result =
        Agent.get(__MODULE__, fn state ->
          Map.get(state.responses, method, %{"message_id" => 55})
        end)

      body = %{"ok" => true, "result" => result}
      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  setup do
    {:ok, _started} = Application.ensure_all_started(:req)
    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_base = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    start_supervised!(BotApi)
    port = BanditServer.start!(fn p -> {Bandit, plug: BotApi, port: p} end)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      if previous_s3,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)

      if previous_base,
        do: SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, previous_base),
        else: SystemsRuntime.delete_env(:salix_im, :telegram_api_base_url)
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)

    connect = %{
      "provider" => "telegram",
      "tenant_id" => tenant,
      "group_id" => group,
      "connect_id" => "con_tg_emoji_#{suffix}",
      "bot_token" => "123:tok",
      "bot_user_id" => "900",
      "bot_username" => "emoji_bot",
      "allowed_chat_ids" => ["-1001"],
      "status" => "connected",
      "created_at" => 1,
      "updated_at" => 1
    }

    managed_connect = %{
      "provider" => "telegram",
      "tenant_id" => tenant,
      "group_id" => group,
      "connect_id" => "con_tg_dm_#{suffix}",
      "bot_token" => "123:tok",
      "bot_user_id" => "900",
      "bot_username" => "emoji_bot",
      "managed_by" => "comma_product",
      "managed_peer_id" => "4242",
      "status" => "connected",
      "created_at" => 1,
      "updated_at" => 1
    }

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group, connect["connect_id"]), connect)

    {:ok,
     tenant: tenant,
     group: group,
     connect: connect,
     managed_connect: managed_connect,
     suffix: suffix}
  end

  test "telegram.set_reaction supports standard emoji, custom_emoji_id, remove, and validates params",
       %{connect: connect, managed_connect: managed} do
    BotApi.respond("setMessageReaction", true)

    assert {:ok, %{"ok" => true}} =
             Telegram.call("agt", connect, "telegram.set_reaction", %{
               "chat_id" => "-1001",
               "message_id" => "12",
               "emoji" => "🔥",
               "is_big" => true
             })

    assert {:ok, %{"ok" => true}} =
             Telegram.call("agt", connect, "telegram.set_reaction", %{
               "chat_id" => "-1001",
               "message_id" => 13,
               "custom_emoji_id" => "5368324170671202286"
             })

    assert {:ok, %{"ok" => true}} =
             Telegram.call("agt", connect, "telegram.set_reaction", %{
               "chat_id" => "-1001",
               "message_id" => "14",
               "remove" => true
             })

    # Managed DM allows its linked peer and rejects other chats.
    assert {:ok, %{"ok" => true}} =
             Telegram.call("agt", managed, "telegram.set_reaction", %{
               "chat_id" => "4242",
               "message_id" => "99",
               "emoji" => "👍"
             })

    assert {:error, _} =
             Telegram.call("agt", managed, "telegram.set_reaction", %{
               "chat_id" => "9999",
               "message_id" => "99",
               "emoji" => "👍"
             })

    # Group connect rejects disallowed chat.
    assert {:error, _} =
             Telegram.call("agt", connect, "telegram.set_reaction", %{
               "chat_id" => "-1009",
               "message_id" => "12",
               "emoji" => "👍"
             })

    # Missing or conflicting reaction params are rejected.
    assert {:error, _} =
             Telegram.call("agt", connect, "telegram.set_reaction", %{
               "chat_id" => "-1001",
               "message_id" => "12"
             })

    assert {:error, _} =
             Telegram.call("agt", connect, "telegram.set_reaction", %{
               "chat_id" => "-1001",
               "message_id" => "12",
               "emoji" => "👍",
               "custom_emoji_id" => "123"
             })

    assert [
             {"setMessageReaction",
              %{
                "chat_id" => "-1001",
                "message_id" => 12,
                "is_big" => true,
                "reaction" => [%{"type" => "emoji", "emoji" => "🔥"}]
              }},
             {"setMessageReaction",
              %{
                "chat_id" => "-1001",
                "message_id" => 13,
                "reaction" => [
                  %{"type" => "custom_emoji", "custom_emoji_id" => "5368324170671202286"}
                ]
              }},
             {"setMessageReaction",
              %{
                "chat_id" => "-1001",
                "message_id" => 14,
                "reaction" => []
              }},
             {"setMessageReaction",
              %{
                "chat_id" => "4242",
                "message_id" => 99,
                "reaction" => [%{"type" => "emoji", "emoji" => "👍"}]
              }}
           ] = BotApi.requests()
  end

  test "telegram.get_sticker_set projects bounded stickers and is readable by workers", %{
    connect: connect,
    managed_connect: managed
  } do
    BotApi.respond("getStickerSet", %{
      "name" => "team_pack",
      "title" => "Team Pack",
      "sticker_type" => "custom_emoji",
      "stickers" => [
        %{
          "file_id" => "file_1",
          "file_unique_id" => "u1",
          "type" => "custom_emoji",
          "emoji" => "🚀",
          "custom_emoji_id" => "5368324170671202286",
          "is_animated" => false,
          "is_video" => false,
          "thumbnail" => %{"file_id" => "ignored_thumb"}
        },
        %{
          "file_id" => "file_2",
          "file_unique_id" => "u2",
          "type" => "custom_emoji",
          "emoji" => "🎉",
          "custom_emoji_id" => "5368324170671202287",
          "is_animated" => true,
          "is_video" => false
        }
      ]
    })

    assert {:ok,
            %{
              "name" => "team_pack",
              "title" => "Team Pack",
              "sticker_type" => "custom_emoji",
              "total_count" => 2,
              "stickers" => [sticker]
            }} =
             Telegram.call("agt", connect, "telegram.get_sticker_set", %{
               "name" => "team_pack",
               "limit" => 1
             })

    assert sticker["file_id"] == "file_1"
    assert sticker["custom_emoji_id"] == "5368324170671202286"
    refute Map.has_key?(sticker, "thumbnail")

    # Works for managed connects too without requiring chat_id.
    assert {:ok, %{"name" => "team_pack"}} =
             Telegram.call("agt", managed, "telegram.get_sticker_set", %{"name" => "team_pack"})

    assert {:error, "name is required"} =
             Telegram.call("agt", connect, "telegram.get_sticker_set", %{})

    # Worker role sees `telegram.get_sticker_set` because its safety is "read".
    real_tenant = SalixStore.Ids.new_tenant_id()
    real_group = SalixStore.Ids.new_group_id(real_tenant)

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(real_tenant, real_group, %{
        "name" => "Worker",
        "role" => "worker"
      })

    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("telegram", worker["agent_id"])
    api_names = Enum.map(apis, & &1["name"])
    assert "telegram.get_sticker_set" in api_names
    refute "telegram.set_reaction" in api_names
    refute "telegram.send_sticker" in api_names
  end

  test "telegram.send_sticker sends by file_id with placement and chat authorization", %{
    connect: connect,
    managed_connect: managed
  } do
    BotApi.respond("sendSticker", %{"message_id" => 77})

    assert {:ok, %{"message_id" => 77}} =
             Telegram.call("agt", connect, "telegram.send_sticker", %{
               "chat_id" => "-1001",
               "sticker" => "CAACAgIAAxkBAAIB",
               "emoji" => "🚀",
               "message_thread_id" => "5",
               "reply_to_message_id" => "42"
             })

    assert {:ok, %{"message_id" => 77}} =
             Telegram.call("agt", managed, "telegram.send_sticker", %{
               "chat_id" => "4242",
               "sticker" => "CAACAgIAAxkBAAIB"
             })

    assert {:error, _} =
             Telegram.call("agt", managed, "telegram.send_sticker", %{
               "chat_id" => "9999",
               "sticker" => "CAACAgIAAxkBAAIB"
             })

    assert [
             {"sendSticker",
              %{
                "chat_id" => "-1001",
                "sticker" => "CAACAgIAAxkBAAIB",
                "emoji" => "🚀",
                "message_thread_id" => "5",
                "reply_parameters" => %{"message_id" => "42"}
              }},
             {"sendSticker",
              %{
                "chat_id" => "4242",
                "sticker" => "CAACAgIAAxkBAAIB"
              }}
           ] = BotApi.requests()
  end

  test "telegram.get_chat with refresh: true fetches live ChatFullInfo and caches reaction metadata",
       %{connect: connect} do
    :ok =
      ProviderObservations.upsert_telegram_chat(connect, %{
        "chat_id" => "-1001",
        "chat_type" => "supergroup",
        "title" => "Old Cached Title"
      })

    # Without refresh, returns cached observation without calling Telegram.
    assert {:ok, %{"chat" => %{"title" => "Old Cached Title"}}} =
             Telegram.call("agt", connect, "telegram.get_chat", %{"chat_id" => "-1001"})

    assert BotApi.requests() == []

    BotApi.respond("getChat", %{
      "id" => -1001,
      "type" => "supergroup",
      "title" => "Engineering Group",
      "sticker_set_name" => "eng_stickers",
      "custom_emoji_sticker_set_name" => "eng_emojis",
      "available_reactions" => [
        %{"type" => "emoji", "emoji" => "👍"},
        %{"type" => "custom_emoji", "custom_emoji_id" => "5368324170671202286"}
      ]
    })

    # With refresh: true, fetches live ChatFullInfo and updates ProviderObservations.
    assert {:ok, %{"title" => "Engineering Group", "sticker_set_name" => "eng_stickers"}} =
             Telegram.call("agt", connect, "telegram.get_chat", %{
               "chat_id" => "-1001",
               "refresh" => true
             })

    assert [{"getChat", %{"chat_id" => "-1001"}}] = BotApi.requests()

    # Subsequent cached read now exposes the refreshed metadata.
    assert {:ok, %{"chat" => cached}} =
             Telegram.call("agt", connect, "telegram.get_chat", %{"chat_id" => "-1001"})

    assert cached["title"] == "Engineering Group"
    assert cached["available_reactions_mode"] == "explicit"
    assert cached["sticker_set_name"] == "eng_stickers"
    assert cached["custom_emoji_sticker_set_name"] == "eng_emojis"
  end

  test "ProviderHTTP formats inbound Telegram stickers and observes message_reaction updates" do
    formatted =
      ProviderHTTP.telegram_message_text(%{
        "sticker" => %{
          "emoji" => "🚀",
          "set_name" => "eng_stickers",
          "file_id" => "CAACAgIAAxkBAAIB",
          "custom_emoji_id" => "5368324170671202286"
        }
      })

    assert formatted =~ "User sent a Telegram sticker:"
    assert formatted =~ "eng_stickers"
    assert formatted =~ "CAACAgIAAxkBAAIB"
    assert formatted =~ "5368324170671202286"

    assert ProviderHTTP.telegram_message_text(%{"sticker" => %{}}) == "[Telegram sticker]"

    connect = %{
      "provider" => "telegram",
      "connect_id" => "con_sticker_obs",
      "bot_user_id" => "900",
      "allowed_chat_ids" => ["-1001"],
      "status" => "connected"
    }

    assert {:ok, :observed} =
             ProviderHTTP.handle_telegram_update(connect, %{
               "update_id" => 101,
               "message_reaction" => %{
                 "chat" => %{"id" => -1001, "type" => "supergroup"},
                 "message_id" => 77,
                 "user" => %{"id" => 12, "is_bot" => false},
                 "new_reaction" => [
                   %{"type" => "emoji", "emoji" => "🔥"},
                   %{"type" => "custom_emoji", "custom_emoji_id" => "777666555"}
                 ]
               }
             })

    assert {:ok, chat} = ProviderObservations.get_telegram_chat("con_sticker_obs", "-1001")
    assert chat["observed_reactions"]["🔥"]["count"] == 1
    assert chat["observed_reactions"]["custom_emoji:777666555"]["count"] == 1

    assert [%{"message_id" => "77", "custom_emoji_ids" => ["777666555"]}] =
             chat["message_custom_emojis"]

    # Disallowed chat reaction is ignored and not recorded.
    assert {:error, :ignored} =
             ProviderHTTP.handle_telegram_update(connect, %{
               "update_id" => 102,
               "message_reaction" => %{
                 "chat" => %{"id" => -9999, "type" => "supergroup"},
                 "message_id" => 78,
                 "user" => %{"id" => 12, "is_bot" => false},
                 "new_reaction" => [%{"type" => "emoji", "emoji" => "👍"}]
               }
             })

    assert {:error, :not_found} =
             ProviderObservations.get_telegram_chat("con_sticker_obs", "-9999")
  end
end
