defmodule SalixIM.LarkSuiteSendAsUserTest do
  @moduledoc """
  Tests for `SalixIM.Provider.LarkSuite.Messages.send_as_user/3` across both
  Feishu and Lark via a local Bandit stub.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.Provider.LarkSuite.{Messages, Region}
  alias SalixIM.Provider.OperationRegistry
  alias SalixIM.TestSupport.BanditServer

  defmodule FakeOpenApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{routes: %{}, requests: []} end, name: __MODULE__)

    def route(method, path, status, body),
      do: Agent.update(__MODULE__, &put_in(&1, [:routes, {method, path}], {status, body}))

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))
    def reset, do: Agent.update(__MODULE__, fn _ -> %{routes: %{}, requests: []} end)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn, length: 1_000_000)

      Agent.update(__MODULE__, fn state ->
        request = %{
          method: conn.method,
          path: conn.request_path,
          query: URI.decode_query(conn.query_string),
          body: if(raw == "", do: nil, else: Jason.decode!(raw)),
          authorization: conn |> get_req_header("authorization") |> List.first()
        }

        %{state | requests: [request | state.requests]}
      end)

      {status, body} =
        Agent.get(__MODULE__, fn state ->
          Map.get(
            state.routes,
            {conn.method, conn.request_path},
            {200, %{"code" => 0, "data" => %{"message_id" => "om_default"}}}
          )
        end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  setup do
    start_supervised!(FakeOpenApi)
    FakeOpenApi.reset()

    port =
      BanditServer.start!(fn port ->
        {Bandit, plug: FakeOpenApi, port: port, startup_log: false}
      end)

    base_url = "http://127.0.0.1:#{port}"

    old_feishu = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    old_lark = SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base_url <> "/open-apis")

    on_exit(fn ->
      if old_feishu,
        do: SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, old_feishu),
        else: SystemsRuntime.delete_env(:salix_im, :feishu_api_base_url)

      if old_lark,
        do: SystemsRuntime.put_env(:salix_im, :lark_api_base_url, old_lark),
        else: SystemsRuntime.delete_env(:salix_im, :lark_api_base_url)
    end)

    :ok
  end

  for {provider, region} <- [{"feishu", Region.feishu()}, {"lark", Region.lark()}] do
    describe "#{provider} send_as_user" do
      test "sends new message to chat_id and open_id with user_access_token and deterministic uuid" do
        region = unquote(Macro.escape(region))

        FakeOpenApi.route("POST", "/open-apis/im/v1/messages", 200, %{
          "code" => 0,
          "data" => %{"message_id" => "om_sent_1", "chat_id" => "oc_chat_1"}
        })

        connect = %{
          "user_access_token" => "u-secret-token",
          "tenant_access_token" => "t-must-not-be-used",
          "app_id" => "cli_ignored",
          "app_secret" => "sec_ignored"
        }

        assert {:ok, res1} =
                 Messages.send_as_user(
                   connect,
                   %{
                     "target_type" => "chat_id",
                     "target_id" => "oc_chat_1",
                     "text" => "Hello team",
                     "idempotency_key" => "req-123",
                     "attribution_applied" => false
                   },
                   region
                 )

        assert res1["message_id"] == "om_sent_1"
        assert res1["attribution_applied"] == false
        assert byte_size(res1["uuid"]) <= 50
        assert res1["uuid"] == Messages.idempotency_uuid("req-123")

        assert {:ok, res2} =
                 Messages.send_as_user(
                   connect,
                   %{
                     "target_type" => "open_id",
                     "target_id" => "ou_peer_1",
                     "text" => "Hi direct",
                     "idempotency_key" => "req-123",
                     "attribution_applied" => true,
                     "attribution_text" => "Sent via Comma"
                   },
                   region
                 )

        assert res2["uuid"] == res1["uuid"]
        assert res2["attribution_applied"] == true

        [req1, req2] = FakeOpenApi.requests()
        assert req1.authorization == "Bearer u-secret-token"
        assert req1.path == "/open-apis/im/v1/messages"
        assert req1.query == %{"receive_id_type" => "chat_id"}
        assert req1.body["receive_id"] == "oc_chat_1"
        assert req1.body["msg_type"] == "text"
        assert Jason.decode!(req1.body["content"]) == %{"text" => "Hello team"}
        assert req1.body["uuid"] == res1["uuid"]

        assert req2.authorization == "Bearer u-secret-token"
        assert req2.query == %{"receive_id_type" => "open_id"}
        assert req2.body["receive_id"] == "ou_peer_1"

        assert Jason.decode!(req2.body["content"]) == %{
                 "text" => "Hi direct\n\n— Sent via Comma"
               }
      end

      test "replies to reply_to_message_id with reply_in_thread and Chinese attribution suffix" do
        region = unquote(Macro.escape(region))

        FakeOpenApi.route("POST", "/open-apis/im/v1/messages/om_parent_9/reply", 200, %{
          "code" => 0,
          "data" => %{
            "message_id" => "om_reply_9",
            "chat_id" => "oc_chat_1",
            "thread_id" => "omt_1"
          }
        })

        assert {:ok, res} =
                 Messages.send_as_user(
                   %{"user_access_token" => "u-reply-token"},
                   %{
                     "target_type" => "chat_id",
                     "target_id" => "oc_chat_1",
                     "reply_to_message_id" => "om_parent_9",
                     "reply_in_thread" => true,
                     "text" => "收到",
                     "idempotency_key" => "reply-9",
                     "attribution_applied" => true,
                     "attribution_text" => "经 Comma 发送"
                   },
                   region
                 )

        assert res["message_id"] == "om_reply_9"
        assert res["thread_id"] == "omt_1"
        assert res["attribution_applied"] == true

        [req] = FakeOpenApi.requests()
        assert req.path == "/open-apis/im/v1/messages/om_parent_9/reply"
        assert req.authorization == "Bearer u-reply-token"
        assert req.body["reply_in_thread"] == true
        assert Jason.decode!(req.body["content"]) == %{"text" => "收到\n\n— 经 Comma 发送"}
      end

      test "refuses missing or blank user_access_token without calling OpenAPI" do
        region = unquote(Macro.escape(region))

        assert {:error, reason} =
                 Messages.send_as_user(
                   %{
                     "tenant_access_token" => "t-app-token",
                     "app_id" => "cli_a",
                     "app_secret" => "sec_a"
                   },
                   %{"target_type" => "chat_id", "target_id" => "oc_1", "text" => "nope"},
                   region
                 )

        assert reason =~ "user_access_token"
        assert FakeOpenApi.requests() == []

        assert {:error, reason2} =
                 Messages.send_as_user(
                   %{"user_access_token" => ""},
                   %{"target_type" => "chat_id", "target_id" => "oc_1", "text" => "nope"},
                   region
                 )

        assert reason2 =~ "user_access_token"
        assert FakeOpenApi.requests() == []
      end

      test "maps 99991679 and 99991672 permission errors to im_speak guidance" do
        region = unquote(Macro.escape(region))

        FakeOpenApi.route("POST", "/open-apis/im/v1/messages", 400, %{
          "code" => 99_991_679,
          "msg" =>
            "Unauthorized. required one of these privileges under the user identity: [im:message.send_as_user]"
        })

        assert {:error, msg_user} =
                 Messages.send_as_user(
                   %{"user_access_token" => "u-no-scope"},
                   %{"target_type" => "chat_id", "target_id" => "oc_1", "text" => "hi"},
                   region
                 )

        assert msg_user =~ "99991679"
        assert msg_user =~ "im_speak"
        assert msg_user =~ "im:message.send_as_user"
        assert msg_user =~ "oauth.request_authorization"

        FakeOpenApi.route("POST", "/open-apis/im/v1/messages", 403, %{
          "code" => 99_991_672,
          "msg" => "Access denied. One of the following scopes is required: [im:message]"
        })

        assert {:error, msg_app} =
                 Messages.send_as_user(
                   %{"user_access_token" => "u-no-app-scope"},
                   %{"target_type" => "chat_id", "target_id" => "oc_1", "text" => "hi"},
                   region
                 )

        assert msg_app =~ "99991672"
        assert msg_app =~ "im_speak"
        assert msg_app =~ "im:message"
      end

      test "member_api_names never exposes send_message, send_text, or reply_text" do
        provider = unquote(provider)
        names = OperationRegistry.member_api_names(provider)

        refute "#{provider}.send_message" in names
        refute "#{provider}.send_text" in names
        refute "#{provider}.reply_text" in names
      end
    end
  end
end
