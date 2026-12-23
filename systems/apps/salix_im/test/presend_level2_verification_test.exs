defmodule SalixIM.PresendLevel2VerificationTest do
  @moduledoc """
  Post-dispatch reconciliation and native Slack Level 2 verification tests across
  Slack PersonalMessages, Feishu/Lark Messages unknown-outcome guards, and native
  `im_api.*` send operations.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.Provider.{Feishu, Lark, Slack}
  alias SalixIM.Provider.LarkSuite.{Messages, Region}
  alias SalixIM.Provider.Slack.PersonalMessages
  alias SalixIM.TestSupport.BanditServer

  defmodule FakeIMApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{routes: %{}, requests: []} end, name: __MODULE__)

    def route(method, path, status, body),
      do: Agent.update(__MODULE__, &put_in(&1, [:routes, {method, path}], {status, [], body}))

    def route(method, path, status, headers, body) when is_list(headers),
      do:
        Agent.update(__MODULE__, &put_in(&1, [:routes, {method, path}], {status, headers, body}))

    def route_fn(method, path, fun) when is_function(fun, 1),
      do: Agent.update(__MODULE__, &put_in(&1, [:routes, {method, path}], fun))

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))
    def reset, do: Agent.update(__MODULE__, fn _ -> %{routes: %{}, requests: []} end)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn, length: 1_000_000)

      parsed_body =
        cond do
          raw == "" -> nil
          match?({:ok, _}, Jason.decode(raw)) -> Jason.decode!(raw)
          true -> URI.decode_query(raw)
        end

      req = %{
        method: conn.method,
        path: conn.request_path,
        query: URI.decode_query(conn.query_string),
        body: parsed_body,
        authorization: conn |> get_req_header("authorization") |> List.first()
      }

      Agent.update(__MODULE__, fn state ->
        %{state | requests: [req | state.requests]}
      end)

      {status, resp_headers, body} =
        Agent.get(__MODULE__, fn state ->
          case Map.get(
                 state.routes,
                 {conn.method, conn.request_path},
                 {200, [], %{"ok" => true, "code" => 0, "data" => %{}}}
               ) do
            fun when is_function(fun, 1) ->
              case fun.(req) do
                {s, h, b} -> {s, h, b}
                {s, b} -> {s, [], b}
              end

            {s, h, b} ->
              {s, h, b}

            {s, b} ->
              {s, [], b}
          end
        end)

      content_type = if(is_binary(body), do: "text/plain", else: "application/json")

      conn =
        Enum.reduce(resp_headers, conn, fn {k, v}, acc ->
          put_resp_header(acc, k, v)
        end)

      conn
      |> put_resp_content_type(content_type)
      |> send_resp(status, if(is_binary(body), do: body, else: Jason.encode!(body)))
    end
  end

  setup do
    start_supervised!(FakeIMApi)
    FakeIMApi.reset()

    port =
      BanditServer.start!(fn port ->
        {Bandit, plug: FakeIMApi, port: port, startup_log: false}
      end)

    base_url = "http://127.0.0.1:#{port}"

    prev_feishu = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    prev_lark = SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
    prev_slack = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)

    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, base_url <> "/api")

    on_exit(fn ->
      restore_env(:salix_im, :feishu_api_base_url, prev_feishu)
      restore_env(:salix_im, :lark_api_base_url, prev_lark)
      restore_env(:salix_im, :slack_api_base_url, prev_slack)
    end)

    :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  describe "Slack.PersonalMessages.send_as_user/2 idempotency metadata and reconciliation" do
    test "attaches operation_ref metadata, reconciles on HTTP 504 when message landed, and returns delivery_outcome_unknown when absent" do
      op_ref = PersonalMessages.operation_ref("idem-slack-1")

      FakeIMApi.route("POST", "/api/chat.postMessage", 504, "Gateway Timeout")

      FakeIMApi.route("GET", "/api/conversations.history", 200, %{
        "ok" => true,
        "messages" => [
          %{
            "ts" => "1734160999.000100",
            "text" => "Hello",
            "metadata" => %{
              "event_type" => "comma_delivery",
              "event_payload" => %{"operation_ref" => op_ref}
            }
          }
        ]
      })

      assert {:ok, reconciled} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0REC1",
                 "text" => "Hello",
                 "idempotency_key" => "idem-slack-1"
               })

      assert reconciled["message_id"] == "1734160999.000100"
      assert reconciled["provider_message_id"] == "1734160999.000100"
      assert reconciled["reconciled"] == true

      post_req = Enum.find(FakeIMApi.requests(), &(&1.path == "/api/chat.postMessage"))
      decoded_meta = Jason.decode!(post_req.body["metadata"])
      assert decoded_meta["event_type"] == "comma_delivery"
      assert decoded_meta["event_payload"]["operation_ref"] == op_ref

      hist_req = Enum.find(FakeIMApi.requests(), &(&1.path == "/api/conversations.history"))
      assert hist_req.query["include_all_metadata"] == "true"

      # When reconciliation does not find the message, fail closed with :delivery_outcome_unknown
      FakeIMApi.route("GET", "/api/conversations.history", 200, %{
        "ok" => true,
        "messages" => []
      })

      assert {:error, :delivery_outcome_unknown} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0REC1",
                 "text" => "Hello again",
                 "idempotency_key" => "idem-slack-2"
               })
    end
  end

  for {provider, region, provider_mod} <- [
        {"feishu", Region.feishu(), Feishu},
        {"lark", Region.lark(), Lark}
      ] do
    describe "#{provider} symmetric unknown-outcome guard" do
      test "Messages.send_as_user maps HTTP 504 to :delivery_outcome_unknown" do
        region = unquote(Macro.escape(region))
        FakeIMApi.route("POST", "/open-apis/im/v1/messages", 504, "Gateway Timeout")

        assert {:error, :delivery_outcome_unknown} =
                 Messages.send_as_user(
                   %{"user_access_token" => "u-tok"},
                   %{
                     "target_type" => "chat_id",
                     "target_id" => "oc_1",
                     "text" => "hello",
                     "idempotency_key" => "k-504"
                   },
                   region
                 )
      end

      test "native im_api #{provider}.send_message wraps 504 as unknown_delivery_outcome_do_not_retry" do
        provider_mod = unquote(provider_mod)
        provider = unquote(provider)

        connect = %{
          "connect_id" => "cn_#{provider}_1",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        FakeIMApi.route("POST", "/open-apis/im/v1/messages", 504, "Gateway Timeout")

        assert {:error, err_504} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_active",
                   "recipient" => "alice@acme.test",
                   "text" => "Hi"
                 })

        assert err_504 =~ "unknown_delivery_outcome_do_not_retry"
      end
    end
  end

  describe "native im_api.slack.send_dm Level 2 verification" do
    test "rejects deleted user, rejects email substring match, reconciles on 504, and returns unknown_delivery_outcome_do_not_retry if absent" do
      connect = %{
        "connect_id" => "cn_slack_1",
        "provider" => "slack",
        "status" => "connected",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T01"
      }

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{
          "id" => "U0DEL",
          "name" => "bob",
          "real_name" => "Bob Former",
          "deleted" => true,
          "profile" => %{"email" => "bob@acme.test"}
        }
      })

      assert {:error, err_del} =
               Slack.call(nil, "t1", connect, "slack.send_dm", %{
                 "user_id" => "U0DEL",
                 "recipient" => "bob@acme.test",
                 "text" => "hello"
               })

      assert err_del =~ "deactivated/deleted"

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{
          "id" => "U0SBOB",
          "name" => "superbob",
          "real_name" => "Super Bob",
          "deleted" => false,
          "profile" => %{"email" => "superbob@acme.test"}
        }
      })

      assert {:error, err_sub} =
               Slack.call(nil, "t1", connect, "slack.send_dm", %{
                 "user_id" => "U0SBOB",
                 "recipient" => "bob@acme.test",
                 "text" => "hello"
               })

      assert err_sub =~ "not \"bob@acme.test\""

      FakeIMApi.route("POST", "/api/conversations.open", 200, %{
        "ok" => true,
        "channel" => %{"id" => "D0DM9"}
      })

      FakeIMApi.route("POST", "/api/chat.postMessage", 504, "Gateway Timeout")

      op_ref = PersonalMessages.operation_ref("dm-idem-1")

      FakeIMApi.route("GET", "/api/conversations.history", 200, %{
        "ok" => true,
        "messages" => [
          %{
            "ts" => "1734160888.000100",
            "metadata" => %{
              "event_type" => "comma_delivery",
              "event_payload" => %{"operation_ref" => op_ref}
            }
          }
        ]
      })

      assert {:ok, %{"channel" => "D0DM9", "ts" => "1734160888.000100", "reconciled" => true}} =
               Slack.call(nil, "t1", connect, "slack.send_dm", %{
                 "user_id" => "U0SBOB",
                 "recipient" => "superbob@acme.test",
                 "text" => "hello",
                 "idempotency_key" => "dm-idem-1"
               })

      FakeIMApi.route("GET", "/api/conversations.history", 200, %{"ok" => true, "messages" => []})

      assert {:error, err_unk} =
               Slack.call(nil, "t1", connect, "slack.send_dm", %{
                 "user_id" => "U0SBOB",
                 "recipient" => "superbob@acme.test",
                 "text" => "hello",
                 "idempotency_key" => "dm-idem-2"
               })

      assert err_unk =~ "unknown_delivery_outcome_do_not_retry"
    end
  end

  describe "P1-2 / P1-4 / P1-5 / P2-1 / P2-2 / P2-3 adversarial regressions" do
    test "P1-2: Slack PersonalMessages reconciles HTTP 500 and skips history on deterministic 4xx/Slack error" do
      op_ref = PersonalMessages.operation_ref("idem-500-1")

      FakeIMApi.route("POST", "/api/chat.postMessage", 500, "Internal Server Error")

      FakeIMApi.route("GET", "/api/conversations.history", 200, %{
        "ok" => true,
        "messages" => [
          %{
            "ts" => "1734161500.000100",
            "metadata" => %{
              "event_type" => "comma_delivery",
              "event_payload" => %{"operation_ref" => op_ref}
            }
          }
        ]
      })

      assert {:ok, %{"reconciled" => true, "message_id" => "1734161500.000100"}} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0FIVE",
                 "text" => "HTTP 500 check",
                 "idempotency_key" => "idem-500-1"
               })

      # Deterministic Slack API error must NOT query conversations.history
      FakeIMApi.reset()

      FakeIMApi.route("POST", "/api/chat.postMessage", 200, %{
        "ok" => false,
        "error" => "channel_not_found"
      })

      assert {:error, "channel_not_found"} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0MISSING",
                 "text" => "Deterministic fail",
                 "idempotency_key" => "idem-4xx-1"
               })

      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/api/conversations.history"))
    end

    test "P2-1: @handle recipients like @lin match username/name instead of being treated as emails" do
      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{
          "id" => "U0LIN",
          "name" => "lin",
          "real_name" => "Lin Chen",
          "deleted" => false,
          "profile" => %{"display_name" => "lin", "email" => "lin@example.com"}
        }
      })

      connect = %{
        "connect_id" => "cn_slack_handle",
        "provider" => "slack",
        "status" => "connected",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T01"
      }

      FakeIMApi.route("POST", "/api/conversations.open", 200, %{
        "ok" => true,
        "channel" => %{"id" => "D0LIN"}
      })

      FakeIMApi.route("POST", "/api/chat.postMessage", 200, %{
        "ok" => true,
        "channel" => "D0LIN",
        "ts" => "1734161555.000100"
      })

      assert {:ok, %{"channel" => "D0LIN"}} =
               Slack.call(nil, "t1", connect, "slack.send_dm", %{
                 "user_id" => "U0LIN",
                 "recipient" => "@lin",
                 "text" => "hi handle"
               })
    end

    test "P2-2: reconcile_oldest_ts uses integer seconds and find_delivery_message reconciles thread replies" do
      oldest = PersonalMessages.reconcile_oldest_ts()
      assert Regex.match?(~r/^\d+$/, oldest)

      op_ref = PersonalMessages.operation_ref("idem-thread-1")

      FakeIMApi.route("POST", "/api/chat.postMessage", 504, "Gateway Timeout")

      FakeIMApi.route("GET", "/api/conversations.replies", 200, %{
        "ok" => true,
        "messages" => [
          %{"ts" => "1734160000.000100", "text" => "root"},
          %{
            "ts" => "1734161600.000200",
            "thread_ts" => "1734160000.000100",
            "metadata" => %{
              "event_type" => "comma_delivery",
              "event_payload" => %{"operation_ref" => op_ref}
            }
          }
        ]
      })

      assert {:ok, %{"reconciled" => true, "message_id" => "1734161600.000200"}} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0THR",
                 "reply_to_message_id" => "1734160000.000100",
                 "text" => "Thread reply",
                 "idempotency_key" => "idem-thread-1"
               })

      replies_req = Enum.find(FakeIMApi.requests(), &(&1.path == "/api/conversations.replies"))
      assert replies_req.query["channel"] == "C0THR"
      assert replies_req.query["ts"] == "1734160000.000100"
      assert replies_req.query["include_all_metadata"] == "true"
      assert Regex.match?(~r/^\d+$/, replies_req.query["oldest"])
    end

    test "P1-4: slack.post_channel_message and slack.reply_message reconcile 504 and return unknown_delivery_outcome_do_not_retry when absent" do
      connect = %{
        "connect_id" => "cn_slack_pub",
        "provider" => "slack",
        "status" => "connected",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T01"
      }

      FakeIMApi.route("POST", "/api/chat.postMessage", 504, "Gateway Timeout")
      FakeIMApi.route("GET", "/api/conversations.history", 200, %{"ok" => true, "messages" => []})
      FakeIMApi.route("GET", "/api/conversations.replies", 200, %{"ok" => true, "messages" => []})

      assert {:error, err_ch} =
               Slack.call(nil, "t1", connect, "slack.post_channel_message", %{
                 "channel" => "C0PUB1",
                 "text" => "Channel post"
               })

      assert err_ch =~ "unknown_delivery_outcome_do_not_retry"

      assert {:error, err_rep} =
               Slack.call(nil, "t1", connect, "slack.reply_message", %{
                 "channel" => "C0PUB1",
                 "thread_ts" => "1734160000.000100",
                 "text" => "Thread post"
               })

      assert err_rep =~ "unknown_delivery_outcome_do_not_retry"
    end

    test "scope[:tool_call_id] populates Level 2 operation_ref for Slack outbound send APIs" do
      connect = %{
        "connect_id" => "cn_slack_tcid",
        "provider" => "slack",
        "status" => "connected",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T01"
      }

      FakeIMApi.route("POST", "/api/chat.postMessage", 200, %{
        "ok" => true,
        "channel" => "C0OUT",
        "ts" => "1734163000.000100"
      })

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{
          "id" => "U0OUT",
          "name" => "lin",
          "real_name" => "Lin Chen",
          "deleted" => false,
          "profile" => %{"email" => "lin@example.com"}
        }
      })

      FakeIMApi.route("POST", "/api/conversations.open", 200, %{
        "ok" => true,
        "channel" => %{"id" => "D0OUT"}
      })

      assert {:ok, _} =
               Slack.call(
                 %{agent_id: nil, tool_call_id: "call_reply_1"},
                 "t1",
                 connect,
                 "slack.reply_message",
                 %{
                   "channel" => "C0OUT",
                   "thread_ts" => "1734160000.000100",
                   "text" => "Reply with tool_call_id"
                 }
               )

      assert {:ok, _} =
               Slack.call(
                 %{agent_id: nil, tool_call_id: "call_chan_1"},
                 "t1",
                 connect,
                 "slack.post_channel_message",
                 %{
                   "channel" => "C0OUT",
                   "text" => "Channel post with tool_call_id"
                 }
               )

      assert {:ok, _} =
               Slack.call(
                 %{agent_id: nil, tool_call_id: "call_dm_1"},
                 "t1",
                 connect,
                 "slack.send_dm",
                 %{
                   "user_id" => "U0OUT",
                   "recipient" => "lin@example.com",
                   "text" => "DM with tool_call_id"
                 }
               )

      op_refs =
        FakeIMApi.requests()
        |> Enum.filter(&(&1.path == "/api/chat.postMessage"))
        |> Enum.map(fn req ->
          meta =
            case req.body["metadata"] do
              raw when is_binary(raw) -> Jason.decode!(raw)
              map when is_map(map) -> map
            end

          meta["event_payload"]["operation_ref"]
        end)

      assert op_refs == [
               PersonalMessages.operation_ref("call_reply_1"),
               PersonalMessages.operation_ref("call_chan_1"),
               PersonalMessages.operation_ref("call_dm_1")
             ]
    end

    test "P1-4 & P1-5 & P2-3: Feishu/Lark forward_message 504, exposed schema, and token-fetch 504 not misclassified" do
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        FakeIMApi.reset()

        connect = %{
          "connect_id" => "cn_#{provider}_p14",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        # P1-4: forward_message 504 -> unknown_delivery_outcome_do_not_retry
        FakeIMApi.route(
          "POST",
          "/open-apis/im/v1/messages/om_fwd_1/forward",
          504,
          "Gateway Timeout"
        )

        assert {:error, err_fwd} =
                 provider_mod.call(nil, connect, "#{provider}.forward_message", %{
                   "message_id" => "om_fwd_1",
                   "chat_id" => "oc_dest"
                 })

        assert err_fwd =~ "unknown_delivery_outcome_do_not_retry"

        # P2-3: tenant_access_token failure (0 message POSTs) is NOT unknown_delivery_outcome_do_not_retry
        FakeIMApi.reset()

        FakeIMApi.route("POST", "/open-apis/auth/v3/tenant_access_token/internal", 504, "Timeout")

        app_connect = %{
          "connect_id" => "cn_#{provider}_tokfail",
          "provider" => provider,
          "status" => "connected",
          "app_id" =>
            "cli_tokfail_#{provider}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "app_secret" => "sec_tokfail"
        }

        assert {:error, err_tok} =
                 provider_mod.call(nil, app_connect, "#{provider}.send_message", %{
                   "chat_id" => "oc_chat_tok",
                   "text" => "Should not say unknown delivery"
                 })

        assert err_tok =~ "tenant_access_token"
        refute err_tok =~ "unknown_delivery_outcome_do_not_retry"

        refute Enum.any?(
                 FakeIMApi.requests(),
                 &String.starts_with?(&1.path, "/open-apis/im/v1/messages")
               )
      end

      # P1-5: recipient is exposed in OperationRegistry (Feishu) and Lark.Manual
      feishu_send =
        Enum.find(
          SalixIM.Provider.OperationRegistry.manual_api_entries("feishu"),
          &(&1["name"] == "feishu.send_message")
        )

      assert Map.has_key?(feishu_send["parameters"], "recipient")

      lark_manual_apis =
        SalixIM.Provider.Lark.Manual.manual()
        |> Map.get("apis", [])

      lark_send = Enum.find(lark_manual_apis, &(&1["name"] == "lark.send_message"))
      assert Map.has_key?(lark_send["parameters"], "recipient")
    end
  end

  describe "R2 P1-3 / P1-4 / P2-1 / P2-2 / P2-3 regressions" do
    test "R2 P1-3: Slack weather card 504 returns unknown_delivery_outcome_do_not_retry; upload_file staging vs completeUploadExternal" do
      connect = %{
        "connect_id" => "cn_slack_card",
        "provider" => "slack",
        "status" => "connected",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T01"
      }

      FakeIMApi.route("POST", "/api/chat.postMessage", 504, "Gateway Timeout")
      FakeIMApi.route("GET", "/api/conversations.history", 200, %{"ok" => true, "messages" => []})

      assert {:error, err_card} =
               Slack.call(nil, "t1", connect, "slack.post_weather_card", %{
                 "channel" => "C0CARD",
                 "location" => "Tokyo",
                 "condition" => "Sunny",
                 "temperature" => 20,
                 "unit" => "C"
               })

      assert err_card =~ "unknown_delivery_outcome_do_not_retry"
    end

    test "R2 P2-1: Slack dm_recipient_matches rejects substring non-email @lin vs linda" do
      connect = %{
        "connect_id" => "cn_slack_sub",
        "provider" => "slack",
        "status" => "connected",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T01"
      }

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{
          "id" => "U0LINDA",
          "name" => "linda",
          "real_name" => "Linda Wu",
          "deleted" => false,
          "profile" => %{"display_name" => "linda", "email" => "linda@acme.test"}
        }
      })

      assert {:error, err_sub} =
               Slack.call(nil, "t1", connect, "slack.send_dm", %{
                 "user_id" => "U0LINDA",
                 "recipient" => "@lin",
                 "text" => "hello"
               })

      assert err_sub =~ "not \"lin\""
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/api/chat.postMessage"))
    end

    test "R2 P2-2 & P2-3 & R3 P2: multi-page reconciliation (page 2 hit, page 3 cap), exact SystemsClock oldest filter across channel/thread/pages, HTTP 408/internal_error vs HTTP 400" do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)
      now_ms = SystemsClock.system_time(:millisecond)
      expected_oldest = Integer.to_string(div(now_ms, 1_000) - 30)
      op_ref_p2 = PersonalMessages.operation_ref("idem-page2")

      FakeIMApi.route("POST", "/api/chat.postMessage", 408, "Request Timeout")

      FakeIMApi.route_fn("GET", "/api/conversations.history", fn req ->
        assert req.query["channel"] == "C0PAGE"
        assert req.query["oldest"] == expected_oldest

        case req.query["cursor"] do
          nil ->
            {200,
             %{
               "ok" => true,
               "messages" => [%{"ts" => "1734162001.000100", "text" => "other"}],
               "response_metadata" => %{"next_cursor" => "cur_2"}
             }}

          "cur_2" ->
            {200,
             %{
               "ok" => true,
               "messages" => [
                 %{
                   "ts" => "1734162002.000100",
                   "metadata" => %{
                     "event_type" => "comma_delivery",
                     "event_payload" => %{"operation_ref" => op_ref_p2}
                   }
                 }
               ],
               "response_metadata" => %{"next_cursor" => ""}
             }}
        end
      end)

      assert {:ok, %{"reconciled" => true, "message_id" => "1734162002.000100"}} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0PAGE",
                 "text" => "Page 2 hit",
                 "idempotency_key" => "idem-page2"
               })

      # Thread reply reconciliation also enforces exact expected_oldest
      FakeIMApi.reset()
      op_ref_thread = PersonalMessages.operation_ref("idem-thread-oldest")
      FakeIMApi.route("POST", "/api/chat.postMessage", 504, "Gateway Timeout")

      FakeIMApi.route_fn("GET", "/api/conversations.replies", fn req ->
        assert req.query["channel"] == "C0THREAD"
        assert req.query["ts"] == "1734161000.000100"
        assert req.query["oldest"] == expected_oldest

        {200,
         %{
           "ok" => true,
           "messages" => [
             %{
               "ts" => "1734162003.000100",
               "thread_ts" => "1734161000.000100",
               "metadata" => %{
                 "event_type" => "comma_delivery",
                 "event_payload" => %{"operation_ref" => op_ref_thread}
               }
             }
           ],
           "response_metadata" => %{"next_cursor" => ""}
         }}
      end)

      assert {:ok, %{"reconciled" => true, "message_id" => "1734162003.000100"}} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0THREAD",
                 "reply_to_message_id" => "1734161000.000100",
                 "text" => "Thread hit",
                 "idempotency_key" => "idem-thread-oldest"
               })

      # 3-page bound: even when page 3 returns next_cursor, stop after 3 pages (exact oldest on every page)
      FakeIMApi.reset()

      FakeIMApi.route("POST", "/api/chat.postMessage", 200, %{
        "ok" => false,
        "error" => "internal_error"
      })

      FakeIMApi.route_fn("GET", "/api/conversations.history", fn req ->
        assert req.query["oldest"] == expected_oldest

        next =
          case req.query["cursor"] do
            nil -> "c2"
            "c2" -> "c3"
            "c3" -> "c4"
            other -> other <> "_next"
          end

        {200,
         %{
           "ok" => true,
           "messages" => [],
           "response_metadata" => %{"next_cursor" => next}
         }}
      end)

      assert {:error, :delivery_outcome_unknown} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0CAP3",
                 "text" => "Page 3 stop",
                 "idempotency_key" => "idem-page3"
               })

      hist_calls = Enum.filter(FakeIMApi.requests(), &(&1.path == "/api/conversations.history"))
      assert length(hist_calls) == 3

      # Real HTTP 400 must NOT query conversations.history
      FakeIMApi.reset()
      FakeIMApi.route("POST", "/api/chat.postMessage", 400, "Bad Request")

      assert {:error, err_400} =
               PersonalMessages.send_as_user("xoxp-test", %{
                 "target_type" => "chat_id",
                 "target_id" => "C0BAD",
                 "text" => "Bad request",
                 "idempotency_key" => "idem-400"
               })

      assert is_binary(err_400)
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/api/conversations.history"))
    end

    test "R2 P1-3 & P1-4: slack.upload_file staging vs completeUploadExternal 504; Feishu & Lark text+attachment partial-send preserves text message_id" do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant_id)

      router =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "role" => "router"
        })

      agent_id = router["agent_id"]

      seed_agent_vfs(agent_id, %{
        "/attachments/report.pdf" => "pdf-bytes"
      })

      base =
        :salix_im
        |> SystemsRuntime.fetch_env!(:slack_api_base_url)
        |> String.replace_suffix("/api", "")

      slack_connect = %{
        "connect_id" => "cn_slack_up",
        "provider" => "slack",
        "status" => "connected",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T01"
      }

      # 1. Staging (files.getUploadURLExternal) 504 -> ordinary error (NOT unknown_delivery_outcome_do_not_retry)
      FakeIMApi.route("POST", "/api/files.getUploadURLExternal", 504, "Gateway Timeout")

      assert {:error, err_stage} =
               Slack.call(agent_id, tenant_id, slack_connect, "slack.upload_file", %{
                 "path" => "/attachments/report.pdf",
                 "channel" => "C0UP"
               })

      refute err_stage =~ "unknown_delivery_outcome_do_not_retry"

      # 2. Staging succeeds, final files.completeUploadExternal 504 -> unknown_delivery_outcome_do_not_retry
      FakeIMApi.reset()

      FakeIMApi.route("POST", "/api/files.getUploadURLExternal", 200, %{
        "ok" => true,
        "upload_url" => base <> "/upload/F1",
        "file_id" => "F1"
      })

      FakeIMApi.route("POST", "/upload/F1", 200, "ok")
      FakeIMApi.route("POST", "/api/files.completeUploadExternal", 504, "Gateway Timeout")

      assert {:error, err_complete} =
               Slack.call(agent_id, tenant_id, slack_connect, "slack.upload_file", %{
                 "path" => "/attachments/report.pdf",
                 "channel" => "C0UP"
               })

      assert err_complete =~ "unknown_delivery_outcome_do_not_retry"

      # 3. R2 P1-4: Feishu & Lark text+file: text succeeds then upload 504 OR file-message POST 504 preserves text message_id
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        connect = %{
          "connect_id" => "cn_#{provider}_combo",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        # Case A: text succeeds, file upload fails with 504
        FakeIMApi.reset()

        FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_combo", 200, %{
          "code" => 0,
          "data" => %{"chat_id" => "oc_combo", "name" => "Combo Chat", "chat_status" => "normal"}
        })

        FakeIMApi.route("POST", "/open-apis/im/v1/messages", 200, %{
          "code" => 0,
          "data" => %{"message_id" => "om_text_sent_a", "chat_id" => "oc_combo"}
        })

        FakeIMApi.route("POST", "/open-apis/im/v1/files", 504, "Gateway Timeout")

        assert {:error, err_upload} =
                 provider_mod.call(agent_id, connect, "#{provider}.send_message", %{
                   "chat_id" => "oc_combo",
                   "text" => "See attached",
                   "path" => "/attachments/report.pdf"
                 })

        assert err_upload =~ "unknown_delivery_outcome_do_not_retry"
        assert err_upload =~ "om_text_sent_a"
        assert err_upload =~ "attachment failed before posting"

        # Case B: text succeeds, file upload succeeds, file-message POST fails with 504
        FakeIMApi.reset()

        FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_combo", 200, %{
          "code" => 0,
          "data" => %{"chat_id" => "oc_combo", "name" => "Combo Chat", "chat_status" => "normal"}
        })

        FakeIMApi.route_fn("POST", "/open-apis/im/v1/messages", fn req ->
          if req.body["msg_type"] == "file" do
            {504, "Gateway Timeout"}
          else
            {200,
             %{
               "code" => 0,
               "data" => %{"message_id" => "om_text_sent_b", "chat_id" => "oc_combo"}
             }}
          end
        end)

        FakeIMApi.route("POST", "/open-apis/im/v1/files", 200, %{
          "code" => 0,
          "data" => %{"file_key" => "file_k_1"}
        })

        assert {:error, err_file_post} =
                 provider_mod.call(agent_id, connect, "#{provider}.send_message", %{
                   "chat_id" => "oc_combo",
                   "text" => "See attached",
                   "path" => "/attachments/report.pdf"
                 })

        assert err_file_post =~ "unknown_delivery_outcome_do_not_retry"
        assert err_file_post =~ "om_text_sent_b"
      end
    end
  end

  defp seed_agent_vfs(agent_id, files) do
    events =
      Enum.map(files, fn {path, body} ->
        {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(agent_id, path, body)
        event
      end)

    if events != [] do
      assert {:ok, _} =
               SalixAgent.AgentWorkspace.seed_operation(
                 agent_id,
                 "presend-level2-seed:" <>
                   Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
                 %{},
                 events
               )
    end
  end
end
