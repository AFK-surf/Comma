defmodule SalixIM.PresendLevel2VerificationTest do
  @moduledoc """
  Level 2 pre-send verification & post-dispatch reconciliation tests across
  Slack PersonalMessages, Feishu/Lark TargetVerification + Messages (100%
  symmetric), and native `im_api.*` send operations.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.Provider.{Feishu, Lark, Slack}
  alias SalixIM.Provider.LarkSuite.{Messages, Region, TargetVerification}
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

  describe "Slack.PersonalMessages.verify_target/4" do
    test "rejects deleted user, user_not_found, and email substring mismatch; accepts exact email" do
      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{
          "id" => "U0DEL1",
          "name" => "former_bob",
          "deleted" => true,
          "profile" => %{"email" => "bob@acme.test", "real_name" => "Bob Former"}
        }
      })

      assert {:error, :target_inactive} =
               PersonalMessages.verify_target("xoxp-test", "open_id", "U0DEL1", nil)

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => false,
        "error" => "user_not_found"
      })

      assert {:error, :target_not_found} =
               PersonalMessages.verify_target("xoxp-test", "open_id", "U0MISSING", nil)

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{
          "id" => "U0SBOB",
          "name" => "superbob",
          "deleted" => false,
          "profile" => %{"email" => "superbob@acme.test", "real_name" => "Super Bob"}
        }
      })

      # Substring email must NOT match
      assert {:error, {:target_recipient_mismatch, %{expected: "bob@acme.test"}}} =
               PersonalMessages.verify_target("xoxp-test", "open_id", "U0SBOB", "bob@acme.test")

      # Exact case-insensitive email matches and returns verified label
      assert {:ok, %{label: "Super Bob", verified: true}} =
               PersonalMessages.verify_target(
                 "xoxp-test",
                 "open_id",
                 "U0SBOB",
                 "SUPERBOB@ACME.TEST"
               )
    end

    test "rejects archived channel, checks DM peer liveness, and handles missing_scope fail-closed when recipient given" do
      FakeIMApi.route("POST", "/api/conversations.info", 200, %{
        "ok" => true,
        "channel" => %{"id" => "C0ARCH", "name" => "old-ops", "is_archived" => true}
      })

      assert {:error, :target_inactive} =
               PersonalMessages.verify_target("xoxp-test", "chat_id", "C0ARCH", nil)

      FakeIMApi.route("POST", "/api/conversations.info", 200, %{
        "ok" => true,
        "channel" => %{
          "id" => "D0DM1",
          "is_im" => true,
          "is_archived" => false,
          "user" => "U0DEL2"
        }
      })

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => true,
        "user" => %{"id" => "U0DEL2", "deleted" => true, "name" => "ex_user"}
      })

      assert {:error, :target_inactive} =
               PersonalMessages.verify_target("xoxp-test", "chat_id", "D0DM1", nil)

      FakeIMApi.route("POST", "/api/users.info", 200, %{
        "ok" => false,
        "error" => "missing_scope"
      })

      assert {:ok, %{label: nil, verified: false}} =
               PersonalMessages.verify_target("xoxp-test", "open_id", "U0NOSCOPE", nil)

      assert {:error, :target_verification_unavailable} =
               PersonalMessages.verify_target(
                 "xoxp-test",
                 "open_id",
                 "U0NOSCOPE",
                 "alice@acme.test"
               )
    end
  end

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
    describe "#{provider} symmetric Level 2 verification & unknown-outcome guard" do
      test "verify_target rejects resigned/frozen/unactivated user, dissolved chat, and email substring mismatch; extracts verified open_id label" do
        region = unquote(Macro.escape(region))
        connect = %{"user_access_token" => "u-tok", "member_only" => true}

        for {status_map, label} <- [
              {%{"is_resigned" => true}, "resigned"},
              {%{"is_frozen" => true}, "frozen"},
              {%{"is_exited" => true}, "exited"},
              {%{"is_activated" => false}, "unactivated"}
            ] do
          FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_#{label}", 200, %{
            "code" => 0,
            "data" => %{
              "user" => %{"open_id" => "ou_#{label}", "name" => "Ex User", "status" => status_map}
            }
          })

          assert {:error, :target_inactive} =
                   TargetVerification.verify_target(
                     connect,
                     "open_id",
                     "ou_#{label}",
                     nil,
                     region
                   )
        end

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_missing", 404, %{
          "code" => 41_001,
          "msg" => "user not found"
        })

        assert {:error, :target_not_found} =
                 TargetVerification.verify_target(connect, "open_id", "ou_missing", nil, region)

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_alice", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_alice",
              "name" => "Alice Lin",
              "email" => "superalice@acme.test",
              "status" => %{"is_activated" => true, "is_resigned" => false}
            }
          }
        })

        # Substring email rejected
        assert {:error, {:target_recipient_mismatch, _}} =
                 TargetVerification.verify_target(
                   connect,
                   "open_id",
                   "ou_alice",
                   "alice@acme.test",
                   region
                 )

        # Exact case-insensitive email passes and populates verified label
        assert {:ok, %{label: "Alice Lin", verified: true}} =
                 TargetVerification.verify_target(
                   connect,
                   "open_id",
                   "ou_alice",
                   "SUPERALICE@ACME.TEST",
                   region
                 )

        FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_gone", 200, %{
          "code" => 0,
          "data" => %{"chat_id" => "oc_gone", "name" => "Old Chat", "chat_status" => "dissolved"}
        })

        assert {:error, :target_inactive} =
                 TargetVerification.verify_target(connect, "chat_id", "oc_gone", nil, region)
      end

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

      test "native im_api #{provider}.send_message verifies direct user recipient & liveness and wraps 504 as unknown_delivery_outcome_do_not_retry" do
        provider_mod = unquote(provider_mod)
        provider = unquote(provider)

        connect = %{
          "connect_id" => "cn_#{provider}_1",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_resigned", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_resigned",
              "name" => "Bob Former",
              "email" => "bob@acme.test",
              "status" => %{"is_resigned" => true}
            }
          }
        })

        assert {:error, err_inactive} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_resigned",
                   "recipient" => "bob@acme.test",
                   "text" => "Hi"
                 })

        assert err_inactive =~ "resigned"

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_active", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_active",
              "name" => "Alice Lin",
              "email" => "alice@acme.test",
              "status" => %{"is_activated" => true, "is_resigned" => false}
            }
          }
        })

        assert {:error, err_mismatch} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_active",
                   "recipient" => "bob@acme.test",
                   "text" => "Hi"
                 })

        assert err_mismatch =~ "not \"bob@acme.test\""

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

      assert {:ok, %{label: "Lin Chen", verified: true}} =
               PersonalMessages.verify_target("xoxp-test", "open_id", "U0LIN", "@lin")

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

      for region <- [Region.feishu(), Region.lark()] do
        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_lin_h", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_lin_h",
              "name" => "lin",
              "email" => "lin@example.com",
              "status" => %{"is_activated" => true}
            }
          }
        })

        assert {:ok, %{label: "lin", verified: true}} =
                 TargetVerification.verify_target(
                   %{"user_access_token" => "u-tok"},
                   "open_id",
                   "ou_lin_h",
                   "@lin",
                   region
                 )
      end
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

    test "P1-4 & P1-5 & P2-3: Feishu/Lark forward_message 504, recipient-less direct user liveness check, exposed schema, and token-fetch 504 not misclassified" do
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        FakeIMApi.reset()

        connect = %{
          "connect_id" => "cn_#{provider}_p14",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        # P1-4: forward_message 504 -> unknown_delivery_outcome_do_not_retry
        FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_dest", 200, %{
          "code" => 0,
          "data" => %{
            "chat_id" => "oc_dest",
            "name" => "Destination Chat",
            "chat_status" => "normal"
          }
        })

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

        # P1-5: standard user_id + text WITHOUT recipient still blocks resigned user
        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_ex_emp", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_ex_emp",
              "name" => "Former",
              "status" => %{"is_resigned" => true}
            }
          }
        })

        assert {:error, err_resigned} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_ex_emp",
                   "text" => "No recipient param passed"
                 })

        assert err_resigned =~ "resigned"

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

  describe "R2 P1-2 / P1-3 / P1-4 / P2-1 / P2-2 / P2-3 regressions" do
    test "R2 P1-2: feishu.send_image verifies recipient before upload; Feishu & Lark user_id_type=email checks recipient" do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant_id)

      router =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "role" => "router"
        })

      agent_id = router["agent_id"]
      seed_agent_vfs(agent_id, %{"/attachments/photo.png" => "png-bytes"})

      connect = %{
        "connect_id" => "cn_fs_media",
        "provider" => "feishu",
        "status" => "connected",
        "tenant_access_token" => "t-tok"
      }

      FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_alice_m", 200, %{
        "code" => 0,
        "data" => %{
          "user" => %{
            "open_id" => "ou_alice_m",
            "name" => "Alice Lin",
            "email" => "alice@acme.test",
            "status" => %{"is_activated" => true}
          }
        }
      })

      assert {:error, err} =
               Feishu.call(agent_id, connect, "feishu.send_image", %{
                 "receive_id" => "ou_alice_m",
                 "receive_id_type" => "open_id",
                 "recipient" => "bob@acme.test",
                 "path" => "/attachments/photo.png"
               })

      assert err =~ "not \"bob@acme.test\""
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/images"))
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

      # Symmetric user_id_type=email verification on Feishu & Lark
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        FakeIMApi.reset()

        c = %{
          "connect_id" => "cn_#{provider}_em",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        FakeIMApi.route("POST", "/open-apis/contact/v3/users/batch_get_id", 200, %{
          "code" => 0,
          "data" => %{
            "user_list" => [%{"email" => "alice@acme.test", "user_id" => "ou_alice_em"}]
          }
        })

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_alice_em", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_alice_em",
              "name" => "Alice Lin",
              "email" => "alice@acme.test",
              "status" => %{"is_activated" => true, "is_resigned" => false}
            }
          }
        })

        FakeIMApi.route("POST", "/open-apis/im/v1/messages", 200, %{
          "code" => 0,
          "data" => %{"message_id" => "om_em_1", "chat_id" => "oc_em_1"}
        })

        # Mismatched email fails closed without any HTTP call
        assert {:error, err_em} =
                 provider_mod.call(nil, c, "#{provider}.send_message", %{
                   "user_id" => "alice@acme.test",
                   "user_id_type" => "email",
                   "recipient" => "bob@acme.test",
                   "text" => "hi"
                 })

        assert err_em =~ "does not match target email"
        assert FakeIMApi.requests() == []

        # Non-email name verified against live directory record: mismatched name fails closed
        assert {:error, err_name} =
                 provider_mod.call(nil, c, "#{provider}.send_message", %{
                   "user_id" => "alice@acme.test",
                   "user_id_type" => "email",
                   "recipient" => "Bob",
                   "text" => "hi"
                 })

        assert err_name =~ "not \"Bob\""
        refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

        # Matching non-email name verified against live directory record succeeds
        assert {:ok, _} =
                 provider_mod.call(nil, c, "#{provider}.send_message", %{
                   "user_id" => "alice@acme.test",
                   "user_id_type" => "email",
                   "recipient" => "Alice Lin",
                   "text" => "hi"
                 })

        # Exact case-insensitive email passes
        assert {:ok, _} =
                 provider_mod.call(nil, c, "#{provider}.send_message", %{
                   "user_id" => "alice@acme.test",
                   "user_id_type" => "email",
                   "recipient" => "ALICE@ACME.TEST",
                   "text" => "hi"
                 })
      end
    end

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

    test "R3 P1-2: Feishu & Lark fail closed without recipient on directory HTTP 503 or missing user record (including feishu.send_image)" do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant_id)

      router =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "role" => "router"
        })

      agent_id = router["agent_id"]

      seed_agent_vfs(agent_id, %{
        "/attachments/photo.png" => <<137, 80, 78, 71, 13, 10, 26, 10>>
      })

      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        connect = %{
          "connect_id" => "cn_#{provider}_fc",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        # 1. Directory HTTP 503 without recipient -> fail-closed, 0 message POSTs
        FakeIMApi.reset()
        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_503", 503, "Service Unavailable")

        assert {:error, err_503} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_503",
                   "text" => "should not send"
                 })

        assert err_503 =~ "Could not verify"
        refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

        # 2. Directory HTTP 200 missing "user" record without recipient -> fail-closed, 0 message POSTs
        FakeIMApi.reset()

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_empty", 200, %{
          "code" => 0,
          "data" => %{}
        })

        assert {:error, err_empty} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_empty",
                   "text" => "should not send"
                 })

        assert err_empty =~ "Could not verify"
        refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))
      end

      # 3. feishu.send_image without recipient when directory returns 200 missing "user" -> 0 uploads & 0 message POSTs
      feishu_connect = %{
        "connect_id" => "cn_feishu_img_fc",
        "provider" => "feishu",
        "status" => "connected",
        "tenant_access_token" => "t-tok"
      }

      FakeIMApi.reset()

      FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_img_empty", 200, %{
        "code" => 0,
        "data" => %{}
      })

      assert {:error, err_img} =
               Feishu.call(agent_id, feishu_connect, "feishu.send_image", %{
                 "receive_id" => "ou_img_empty",
                 "receive_id_type" => "open_id",
                 "path" => "/attachments/photo.png"
               })

      assert err_img =~ "Could not verify"
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/images"))
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

      # 4. R4 invariant 2: Feishu & Lark fail closed on empty data.user == %{} AND on HTTP 503 whose
      # x-tt-logid contains permission code substring "40004"; genuine HTTP 403 code 99991672 with
      # recipient: nil still degrades cleanly (zero new OAuth scope commitment).
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        connect = %{
          "connect_id" => "cn_#{provider}_r4",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        # 4a. data.user == %{} with recipient: nil -> fail-closed, 0 message POSTs
        FakeIMApi.reset()

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_empty_user", 200, %{
          "code" => 0,
          "data" => %{"user" => %{}}
        })

        assert {:error, err_empty_user} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_empty_user",
                   "text" => "should not send"
                 })

        assert err_empty_user =~ "Could not verify"
        refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

        # 4b. HTTP 503 with x-tt-logid containing "40004" and recipient: nil -> fail-closed, 0 message POSTs
        FakeIMApi.reset()

        FakeIMApi.route(
          "GET",
          "/open-apis/contact/v3/users/ou_503_logid",
          503,
          [{"x-tt-logid", "2026121640004abc"}],
          "Service Unavailable"
        )

        assert {:error, err_503_logid} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_503_logid",
                   "text" => "should not send"
                 })

        assert err_503_logid =~ "Could not verify"
        refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

        # 4c. Positive control: genuine HTTP 403 permission code 99991672 with recipient: nil -> allowed
        FakeIMApi.reset()

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_perm_ok", 403, %{
          "code" => 99_991_672,
          "msg" => "no contact scope"
        })

        FakeIMApi.route("POST", "/open-apis/im/v1/messages", 200, %{
          "code" => 0,
          "data" => %{"message_id" => "om_perm_sent"}
        })

        assert {:ok, %{"message" => %{"message_id" => "om_perm_sent"}}} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "ou_perm_ok",
                   "text" => "allowed when missing scope"
                 })
      end

      # 4d. feishu.send_image with data.user == %{} and HTTP 503 x-tt-logid containing "40004" -> 0 uploads & 0 POSTs
      FakeIMApi.reset()

      FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_img_empty_user", 200, %{
        "code" => 0,
        "data" => %{"user" => %{}}
      })

      assert {:error, err_img_eu} =
               Feishu.call(agent_id, feishu_connect, "feishu.send_image", %{
                 "receive_id" => "ou_img_empty_user",
                 "receive_id_type" => "open_id",
                 "path" => "/attachments/photo.png"
               })

      assert err_img_eu =~ "Could not verify"
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/images"))
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

      FakeIMApi.reset()

      FakeIMApi.route(
        "GET",
        "/open-apis/contact/v3/users/ou_img_503_logid",
        503,
        [{"x-tt-logid", "2026121640004abc"}],
        "Service Unavailable"
      )

      assert {:error, err_img_503} =
               Feishu.call(agent_id, feishu_connect, "feishu.send_image", %{
                 "receive_id" => "ou_img_503_logid",
                 "receive_id_type" => "open_id",
                 "path" => "/attachments/photo.png"
               })

      assert err_img_503 =~ "Could not verify"
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/images"))
      refute Enum.any?(FakeIMApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))
    end
  end

  describe "PR7 Pillar 3: Feishu & Lark verify_native_target" do
    test "explicit chat_id in send_message and forward_message verifies liveness, recipient, and fails closed" do
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        connect = %{
          "connect_id" => "cn_#{provider}_chat_l2",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        for api <- ["#{provider}.send_message", "#{provider}.forward_message"] do
          base_params =
            if String.ends_with?(api, "forward_message"),
              do: %{"message_id" => "om_src_1"},
              else: %{"text" => "hello"}

          # 1. 404 / not-found chat -> blocked, 0 POSTs
          FakeIMApi.reset()

          FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_missing", 404, %{
            "code" => 232_002,
            "msg" => "chat not found"
          })

          assert {:error, err_404} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.put(base_params, "chat_id", "oc_missing")
                   )

          assert err_404 =~ "was not found"
          refute Enum.any?(FakeIMApi.requests(), &(&1.method == "POST"))

          # 2. Dissolved/disbanded chat -> blocked, 0 POSTs
          FakeIMApi.reset()

          FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_dissolved", 200, %{
            "code" => 0,
            "data" => %{
              "chat_id" => "oc_dissolved",
              "name" => "Old Team",
              "chat_status" => "dissolved"
            }
          })

          assert {:error, err_dis} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.put(base_params, "chat_id", "oc_dissolved")
                   )

          assert err_dis =~ "dissolved or disbanded"
          refute Enum.any?(FakeIMApi.requests(), &(&1.method == "POST"))

          # 3. Recipient mismatch -> blocked, 0 POSTs
          FakeIMApi.reset()

          FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_ops", 200, %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_ops", "name" => "Ops Alerts", "chat_status" => "normal"}
          })

          assert {:error, err_mis} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.merge(base_params, %{"chat_id" => "oc_ops", "recipient" => "Design"})
                   )

          assert err_mis =~ "not \"Design\""
          refute Enum.any?(FakeIMApi.requests(), &(&1.method == "POST"))

          # 4. HTTP 503 and empty payload -> fail-closed, 0 POSTs
          FakeIMApi.reset()
          FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_503", 503, "Service Unavailable")

          assert {:error, err_503} =
                   provider_mod.call(nil, connect, api, Map.put(base_params, "chat_id", "oc_503"))

          assert err_503 =~ "Could not verify"
          refute Enum.any?(FakeIMApi.requests(), &(&1.method == "POST"))

          FakeIMApi.reset()

          FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_empty", 200, %{
            "code" => 0,
            "data" => %{}
          })

          assert {:error, err_empty} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.put(base_params, "chat_id", "oc_empty")
                   )

          assert err_empty =~ "Could not verify"
          refute Enum.any?(FakeIMApi.requests(), &(&1.method == "POST"))

          # 5. Valid active chat with matching recipient -> succeeds
          FakeIMApi.reset()

          FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_ok", 200, %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_ok", "name" => "Ops Alerts", "chat_status" => "normal"}
          })

          post_path =
            if String.ends_with?(api, "forward_message"),
              do: "/open-apis/im/v1/messages/om_src_1/forward",
              else: "/open-apis/im/v1/messages"

          FakeIMApi.route("POST", post_path, 200, %{
            "code" => 0,
            "data" => %{"message_id" => "om_chat_ok", "chat_id" => "oc_ok"}
          })

          assert {:ok, _} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.merge(base_params, %{"chat_id" => "oc_ok", "recipient" => "Ops Alerts"})
                   )
        end

        # Same-origin ordinary reply without recipient skips redundant GET /im/v1/chats/:chat_id,
        # whereas forward_message to the same chat_id still verifies it.
        FakeIMApi.reset()

        reply_origin = %{
          "provider" => provider,
          "provider_context" => %{
            "connect_id" => connect["connect_id"],
            "chat_id" => "oc_live_origin"
          }
        }

        FakeIMApi.route("POST", "/open-apis/im/v1/messages", 200, %{
          "code" => 0,
          "data" => %{"message_id" => "om_same_origin", "chat_id" => "oc_live_origin"}
        })

        prev_ctx = Process.get(:salix_im_provider_tool_context)
        Process.put(:salix_im_provider_tool_context, %{"reply_origin" => reply_origin})

        try do
          assert {:ok, _} =
                   provider_mod.call(nil, connect, "#{provider}.send_message", %{
                     "text" => "replying in live origin chat"
                   })
        after
          if is_nil(prev_ctx),
            do: Process.delete(:salix_im_provider_tool_context),
            else: Process.put(:salix_im_provider_tool_context, prev_ctx)
        end

        refute Enum.any?(
                 FakeIMApi.requests(),
                 &(&1.method == "GET" and String.starts_with?(&1.path, "/open-apis/im/v1/chats/"))
               )
      end
    end

    test "user_id_type=email in send_message and forward_message resolves via directory and blocks missing/resigned/503" do
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        connect = %{
          "connect_id" => "cn_#{provider}_email_l2",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        for api <- ["#{provider}.send_message", "#{provider}.forward_message"] do
          base_params =
            if String.ends_with?(api, "forward_message"),
              do: %{"message_id" => "om_src_em", "user_id_type" => "email"},
              else: %{"text" => "hello", "user_id_type" => "email"}

          # 1. Nonexistent email (empty user_list) -> blocked, 0 message POSTs
          FakeIMApi.reset()

          FakeIMApi.route("POST", "/open-apis/contact/v3/users/batch_get_id", 200, %{
            "code" => 0,
            "data" => %{"user_list" => [%{"email" => "ghost@acme.test"}]}
          })

          assert {:error, err_nf} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.put(base_params, "user_id", "ghost@acme.test")
                   )

          assert err_nf =~ "was not found"

          refute Enum.any?(
                   FakeIMApi.requests(),
                   &String.starts_with?(&1.path, "/open-apis/im/v1/messages")
                 )

          # 2. Resigned user behind email -> blocked, 0 message POSTs
          FakeIMApi.reset()

          FakeIMApi.route("POST", "/open-apis/contact/v3/users/batch_get_id", 200, %{
            "code" => 0,
            "data" => %{
              "user_list" => [%{"email" => "former@acme.test", "user_id" => "ou_former_em"}]
            }
          })

          FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_former_em", 200, %{
            "code" => 0,
            "data" => %{
              "user" => %{
                "open_id" => "ou_former_em",
                "name" => "Former Person",
                "email" => "former@acme.test",
                "status" => %{"is_resigned" => true}
              }
            }
          })

          assert {:error, err_resigned} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.put(base_params, "user_id", "former@acme.test")
                   )

          assert err_resigned =~ "resigned"

          refute Enum.any?(
                   FakeIMApi.requests(),
                   &String.starts_with?(&1.path, "/open-apis/im/v1/messages")
                 )

          # 3. HTTP 503 on batch_get_id -> fail-closed, 0 message POSTs
          FakeIMApi.reset()

          FakeIMApi.route(
            "POST",
            "/open-apis/contact/v3/users/batch_get_id",
            503,
            "Service Unavailable"
          )

          assert {:error, err_503} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.put(base_params, "user_id", "alice@acme.test")
                   )

          assert err_503 =~ "Could not verify"

          refute Enum.any?(
                   FakeIMApi.requests(),
                   &String.starts_with?(&1.path, "/open-apis/im/v1/messages")
                 )

          # 4. Active user + matching non-email recipient name -> succeeds
          FakeIMApi.reset()

          FakeIMApi.route("POST", "/open-apis/contact/v3/users/batch_get_id", 200, %{
            "code" => 0,
            "data" => %{
              "user_list" => [%{"email" => "lin@example.com", "user_id" => "ou_lin_em"}]
            }
          })

          FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_lin_em", 200, %{
            "code" => 0,
            "data" => %{
              "user" => %{
                "open_id" => "ou_lin_em",
                "name" => "Lin Chen",
                "email" => "lin@example.com",
                "status" => %{"is_activated" => true, "is_resigned" => false}
              }
            }
          })

          post_path =
            if String.ends_with?(api, "forward_message"),
              do: "/open-apis/im/v1/messages/om_src_em/forward",
              else: "/open-apis/im/v1/messages"

          FakeIMApi.route("POST", post_path, 200, %{
            "code" => 0,
            "data" => %{"message_id" => "om_em_ok", "chat_id" => "oc_em_ok"}
          })

          assert {:ok, _} =
                   provider_mod.call(
                     nil,
                     connect,
                     api,
                     Map.merge(base_params, %{
                       "user_id" => "lin@example.com",
                       "recipient" => "Lin Chen"
                     })
                   )

          # Assert the final write request actually bound to resolved open_id (not raw email)!
          post_req =
            Enum.find(FakeIMApi.requests(), &(&1.method == "POST" and &1.path == post_path))

          assert post_req.query["receive_id_type"] == "open_id"
          assert post_req.body["receive_id"] == "ou_lin_em"
        end
      end
    end

    test "email binds to open_id across send_text/send_image/send_file, rejects explicit recipient on 99991672, and blocks contradictory user/chat records" do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant_id)

      router =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "role" => "router"
        })

      agent_id = router["agent_id"]

      seed_agent_vfs(agent_id, %{
        "/attachments/pic.png" => <<137, 80, 78, 71, 13, 10, 26, 10>>,
        "/attachments/doc.pdf" => "pdf-data"
      })

      feishu_connect = %{
        "connect_id" => "cn_fs_p6",
        "provider" => "feishu",
        "status" => "connected",
        "tenant_access_token" => "t-tok"
      }

      # 1. feishu.send_text, send_image, send_file with receive_id_type=email bind final POST to open_id
      for {api, extra_params} <- [
            {"feishu.send_text", %{"text" => "hi raw"}},
            {"feishu.send_image", %{"path" => "/attachments/pic.png"}},
            {"feishu.send_file", %{"path" => "/attachments/doc.pdf"}}
          ] do
        FakeIMApi.reset()

        FakeIMApi.route("POST", "/open-apis/contact/v3/users/batch_get_id", 200, %{
          "code" => 0,
          "data" => %{"user_list" => [%{"email" => "lin@example.com", "user_id" => "ou_lin_raw"}]}
        })

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_lin_raw", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_lin_raw",
              "name" => "Lin Chen",
              "email" => "lin@example.com",
              "status" => %{"is_activated" => true, "is_resigned" => false}
            }
          }
        })

        FakeIMApi.route("POST", "/open-apis/im/v1/images", 200, %{
          "code" => 0,
          "data" => %{"image_key" => "img_k_1"}
        })

        FakeIMApi.route("POST", "/open-apis/im/v1/files", 200, %{
          "code" => 0,
          "data" => %{"file_key" => "file_k_1"}
        })

        FakeIMApi.route("POST", "/open-apis/im/v1/messages", 200, %{
          "code" => 0,
          "data" => %{"message_id" => "om_raw_ok", "chat_id" => "oc_raw_ok"}
        })

        assert {:ok, _} =
                 Feishu.call(
                   agent_id,
                   feishu_connect,
                   api,
                   Map.merge(extra_params, %{
                     "receive_id" => "lin@example.com",
                     "receive_id_type" => "email"
                   })
                 )

        msg_req =
          Enum.find(
            FakeIMApi.requests(),
            &(&1.method == "POST" and &1.path == "/open-apis/im/v1/messages")
          )

        assert msg_req.query["receive_id_type"] == "open_id"
        assert msg_req.body["receive_id"] == "ou_lin_raw"
      end

      # 2. Symmetric Feishu & Lark checks for permission error with explicit recipient & contradictory records
      for {provider, provider_mod} <- [{"feishu", Feishu}, {"lark", Lark}] do
        connect = %{
          "connect_id" => "cn_#{provider}_p6",
          "provider" => provider,
          "status" => "connected",
          "tenant_access_token" => "t-tok"
        }

        # 2a. Explicit recipient (even matching email!) + 99991672 on batch_get_id -> fail closed, 0 POSTs
        FakeIMApi.reset()

        FakeIMApi.route("POST", "/open-apis/contact/v3/users/batch_get_id", 403, %{
          "code" => 99_991_672,
          "msg" => "no contact scope"
        })

        assert {:error, err_perm} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "lin@example.com",
                   "user_id_type" => "email",
                   "recipient" => "lin@example.com",
                   "text" => "must not send"
                 })

        assert err_perm =~ "Could not verify"

        refute Enum.any?(
                 FakeIMApi.requests(),
                 &String.starts_with?(&1.path, "/open-apis/im/v1/messages")
               )

        # 2b. Contradictory email/open_id in directory user record -> fail closed, 0 POSTs
        FakeIMApi.reset()

        FakeIMApi.route("POST", "/open-apis/contact/v3/users/batch_get_id", 200, %{
          "code" => 0,
          "data" => %{"user_list" => [%{"email" => "lin@example.com", "user_id" => "ou_lin_c"}]}
        })

        FakeIMApi.route("GET", "/open-apis/contact/v3/users/ou_lin_c", 200, %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_lin_c",
              "name" => "Other Person",
              "email" => "other@example.com",
              "status" => %{"is_activated" => true}
            }
          }
        })

        assert {:error, err_contra_email} =
                 provider_mod.call(nil, connect, "#{provider}.send_message", %{
                   "user_id" => "lin@example.com",
                   "user_id_type" => "email",
                   "text" => "must not send"
                 })

        assert err_contra_email =~ "Could not verify"

        refute Enum.any?(
                 FakeIMApi.requests(),
                 &String.starts_with?(&1.path, "/open-apis/im/v1/messages")
               )

        # 2c. Contradictory chat_id in GET /im/v1/chats/oc_A returning chat_id: "oc_B", name: "Ops"
        #     with recipient: "Ops" -> fail closed on both send_message and forward_message, 0 POSTs!
        for api <- ["#{provider}.send_message", "#{provider}.forward_message"] do
          FakeIMApi.reset()

          FakeIMApi.route("GET", "/open-apis/im/v1/chats/oc_A", 200, %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_B", "name" => "Ops", "chat_status" => "normal"}
          })

          params =
            if String.ends_with?(api, "forward_message"),
              do: %{"message_id" => "om_c1", "chat_id" => "oc_A", "recipient" => "Ops"},
              else: %{"chat_id" => "oc_A", "recipient" => "Ops", "text" => "must not send"}

          assert {:error, err_contra_chat} = provider_mod.call(nil, connect, api, params)
          assert err_contra_chat =~ "Could not verify"
          refute Enum.any?(FakeIMApi.requests(), &(&1.method == "POST"))
        end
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
