defmodule SalixIM.CrossSwarmAskCardsTest do
  @moduledoc """
  Cross-Swarm ask approval cards on Feishu and Lark (`SalixIM.CrossSwarmAskCards`):
  pending header color, press handling on request URL and long connection,
  and updating cards to green on approval or grey on rejection/expiry.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{CrossSwarmAskCards, LarkInbound, ProviderHTTP}
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Ids, Keys}

  @token "verification-token"
  @ask_id "8960a896-e72e-44d7-a688-538d254e3cbf"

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
            %{"code" => 0, "msg" => "ok", "data" => %{"message_id" => "om_card"}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(data))
    end
  end

  defmodule Asks do
    @moduledoc "CFT's decision, scripted: reports the request and answers what the test set."
    def decide(request) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_im, :cross_swarm_test_pid),
        {:decide, request}
      )

      SystemsRuntime.get_env(:salix_im, :cross_swarm_test_answer)
    end
  end

  defmodule AppStore do
    @moduledoc false
    def get_feishu_tenant_app(_tenant_id, _app_id),
      do: {:ok, %{"app_id" => "", "verification_token" => "verification-token"}}
  end

  setup ctx do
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
          cross_swarm_test_pid: SystemsRuntime.Proc.self(),
          cross_swarm_asks_mod: Asks,
          provider_app_store_mod: AppStore
        ],
        do: SystemsRuntime.Test.put_env(:salix_im, key, value)

    on_exit(fn ->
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
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    connect_id = "con_#{ctx.provider}_#{suffix}"

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "project_kind" => "standard",
      "inbound_whitelist" => %{
        "restricted" => true,
        "members" => ["provider_user|#{connect_id}|ou_lead"]
      }
    })

    connect = %{
      "provider" => ctx.provider,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "app_id" => "cli_#{ctx.provider}_#{suffix}",
      "app_name" => "SalesBot",
      "app_secret" => "secret",
      "verification_token" => @token,
      "bot_open_id" => "ou_bot",
      "events" => "socket",
      "status" => "connected",
      "created_at" => 1,
      "updated_at" => 1
    }

    {:ok, _created} = CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), connect)
    %{connect: connect}
  end

  @view %{
    "ask_id" => @ask_id,
    "source_name" => "Support",
    "question" => "What is the SLA?",
    "draft" => "24 hours.",
    "status" => "pending_approval",
    "draft_limit" => 1_500,
    "card_approvable" => true
  }

  defp press(operator, decision) do
    %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => "ev_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "event_type" => "card.action.trigger",
        "tenant_key" => "tk",
        "token" => @token
      },
      "event" => %{
        "operator" => %{"open_id" => operator},
        "action" => %{
          "tag" => "button",
          "value" => %{
            "cft_cross_swarm_ask" => true,
            "ask_id" => @ask_id,
            "decision" => decision
          }
        },
        "context" => %{"open_message_id" => "om_card", "open_chat_id" => "oc_p2p"}
      }
    }
  end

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

  for provider <- ~w(feishu lark) do
    @tag provider: provider
    test "#{provider}: pending card is blue and decided cards turn green or grey", %{
      connect: connect,
      provider: provider
    } do
      assert {:ok, "om_card"} =
               CrossSwarmAskCards.send(
                 connect["tenant_id"],
                 connect["group_id"],
                 connect["connect_id"],
                 "ou_lead",
                 @view
               )

      assert_received {:open_api, "POST", ["im", "v1", "messages"], body}
      assert Jason.decode!(body["content"])["header"]["template"] == "blue"

      for {status, decision, expected_template} <- [
            {"delivered", "approve", "green"},
            {"rejected", "reject", "grey"},
            {"expired", "approve", "grey"}
          ] do
        decided_view = Map.merge(@view, %{"status" => status, "decided_by_open_id" => "ou_lead"})

        SystemsRuntime.Test.put_env(
          :salix_im,
          :cross_swarm_test_answer,
          {:ok,
           %{
             "view" => decided_view,
             "cards" => [
               %{
                 "connect_id" => connect["connect_id"],
                 "message_id" => "om_other",
                 "decided_by_open_id" => "ou_lead"
               }
             ]
           }}
        )

        for deliver <- [&socket/3, &request_url/3] do
          assert {:ok, %{"card" => %{"data" => card}}} =
                   deliver.(provider, connect, press("ou_lead", decision))

          assert card["header"]["template"] == expected_template
          assert_received {:decide, _request}
          assert_received {:open_api, "PATCH", ["im", "v1", "messages", "om_other"], patch_body}
          assert Jason.decode!(patch_body["content"])["header"]["template"] == expected_template
        end
      end

      assert :ok =
               CrossSwarmAskCards.update(
                 connect["tenant_id"],
                 connect["group_id"],
                 connect["connect_id"],
                 "om_api",
                 Map.merge(@view, %{"status" => "delivered", "decided_by_open_id" => "ou_lead"})
               )

      assert_received {:open_api, "PATCH", ["im", "v1", "messages", "om_api"], patch_body}
      assert Jason.decode!(patch_body["content"])["header"]["template"] == "green"
    end
  end
end
