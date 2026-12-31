defmodule SalixIM.DreamingSkillCardsTest do
  @moduledoc """
  Dreaming Skill approval cards on Feishu and Lark (`SalixIM.DreamingSkillCards`):
  the card that goes out, and a press on the request URL and the long
  connection reaching CFT's decision with the operator from the callback.
  CFT's side (`SalixIM.Ports.DreamingSkillProposals`) is scripted here; the
  decision itself is tested end to end in `bridge_for_teams_web`.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{DreamingSkillCards, LarkInbound, ProviderHTTP}
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Ids, Keys}

  @token "verification-token"
  @proposal "8960a896-e72e-44d7-a688-538d254e3cbf"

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

  defmodule Proposals do
    @moduledoc "CFT's decision, scripted: reports the request and answers what the test set."
    def decide(request) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_im, :dreaming_test_pid),
        {:decide, request}
      )

      SystemsRuntime.get_env(:salix_im, :dreaming_test_answer)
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
          dreaming_test_pid: SystemsRuntime.Proc.self(),
          dreaming_skill_proposals_mod: Proposals,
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

    # The `"cxo"` Group admits only the owners its whitelist lists, card
    # presses included. An owner demoted a moment ago is still listed until
    # the owner sync runs.
    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "project_kind" => "cxo",
      "inbound_whitelist" => %{
        "restricted" => true,
        "members" => Enum.map(["ou_owner", "ou_demoted"], &"provider_user|#{connect_id}|#{&1}")
      }
    })

    connect = %{
      "provider" => ctx.provider,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "app_id" => "cli_#{ctx.provider}_#{suffix}",
      "app_name" => "CxoBot",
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
    "proposal_id" => @proposal,
    "skill_name" => "weekly-recap",
    "skill_description" => "Weekly recap",
    "skill_body" => "Summarize the week.",
    "targets" => ["Sales", "Support"],
    "status" => "pending",
    "body_limit" => 1_500,
    "card_approvable" => true,
    "delivery" => %{}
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
            "cft_dreaming_skill" => true,
            "proposal_id" => @proposal,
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
    test "#{provider}: the card names the Skill and targets and goes to the owner", %{
      connect: connect,
      provider: provider
    } do
      assert {:ok, "om_card"} =
               DreamingSkillCards.send(
                 connect["tenant_id"],
                 connect["group_id"],
                 connect["connect_id"],
                 "ou_owner",
                 @view
               )

      assert_received {:open_api, "POST", ["im", "v1", "messages"], body}
      assert body["receive_id"] == "ou_owner"
      card = Jason.decode!(body["content"])
      assert card["header"]["template"] == "violet"
      text = Jason.encode!(card)
      assert text =~ "weekly-recap"
      assert text =~ "Sales"
      assert text =~ "Summarize the week."

      button_labels =
        for %{"tag" => "button", "text" => %{"content" => label}} <- card["body"]["elements"],
            do: label

      if provider == "feishu" do
        assert text =~ "Skill“weekly-recap”"
        refute text =~ "「"
        assert button_labels == ["批准下发", "拒绝下发"]
      else
        assert button_labels == ["Approve delivery", "Reject delivery"]
      end

      assert [
               %{
                 "cft_dreaming_skill" => true,
                 "proposal_id" => @proposal,
                 "decision" => "approve"
               },
               _
             ] =
               for(
                 %{"tag" => "button", "behaviors" => [%{"value" => v}]} <-
                   card["body"]["elements"],
                 do: v
               )

      # A Skill too long to show in full gets no approve button.
      {:ok, _} =
        DreamingSkillCards.send(
          connect["tenant_id"],
          connect["group_id"],
          connect["connect_id"],
          "ou_owner",
          Map.put(@view, "card_approvable", false)
        )

      assert_received {:open_api, "POST", ["im", "v1", "messages"], long}
      long_card = Jason.decode!(long["content"])
      long_text = Jason.encode!(long_card)

      if provider == "feishu" do
        assert long_text =~ "前往后台或通过 API 看完全文后再批准。"
      end

      assert [%{"decision" => "reject"}] =
               for(
                 %{"tag" => "button", "behaviors" => [%{"value" => v}]} <-
                   long_card["body"]["elements"],
                 do: v
               )
    end

    @tag provider: provider
    test "#{provider}: the card shows the Skill text up to CFT's body_limit, and none without it",
         %{connect: connect} do
      send_view = fn view ->
        {:ok, _} =
          DreamingSkillCards.send(
            connect["tenant_id"],
            connect["group_id"],
            connect["connect_id"],
            "ou_owner",
            view
          )

        assert_received {:open_api, "POST", ["im", "v1", "messages"], body}
        body["content"] |> Jason.decode!() |> Jason.encode!()
      end

      cut = send_view.(Map.put(@view, "body_limit", 9))
      assert cut =~ "Summarize…"
      refute cut =~ "Summarize the"

      without = send_view.(Map.delete(@view, "body_limit"))
      refute without =~ "Summarize"
    end

    @tag provider: provider
    test "#{provider}: a press reaches CFT with the callback's operator, on both deliveries", %{
      connect: connect,
      provider: provider
    } do
      decided = Map.merge(@view, %{"status" => "approved", "decided_by_open_id" => "ou_owner"})

      SystemsRuntime.Test.put_env(
        :salix_im,
        :dreaming_test_answer,
        {:ok, %{"view" => decided, "cards" => []}}
      )

      for deliver <- [&socket/3, &request_url/3] do
        assert {:ok, %{"toast" => %{"type" => "success"}, "card" => %{"data" => card}}} =
                 deliver.(provider, connect, press("ou_owner", "approve"))

        assert card["header"]["template"] == "green"
        assert Jason.encode!(card) =~ "ou_owner"
        assert_received {:decide, request}

        assert Map.take(request, ["operator_open_id", "proposal_id", "decision", "message_id"]) ==
                 %{
                   "operator_open_id" => "ou_owner",
                   "proposal_id" => @proposal,
                   "decision" => "approve",
                   "message_id" => "om_card"
                 }

        assert request["connect_id"] == connect["connect_id"]
        assert request["group_id"] == connect["group_id"]
      end

      # Approved, still delivering: the card says so instead of a count.
      SystemsRuntime.Test.put_env(
        :salix_im,
        :dreaming_test_answer,
        {:ok, %{"view" => Map.put(decided, "delivery_pending", true), "cards" => []}}
      )

      assert {:ok, %{"card" => %{"data" => pending_card}}} =
               socket(provider, connect, press("ou_owner", "approve"))

      assert_received {:decide, _request}
      pending_text = Jason.encode!(pending_card)
      assert pending_text =~ if(provider == "feishu", do: "正在下发…", else: "Delivering…")
      refute pending_text =~ "……"
      refute pending_text =~ if(provider == "feishu", do: "已下发", else: "Delivered:")

      SystemsRuntime.Test.put_env(:salix_im, :dreaming_test_answer, {:refused, :not_owner})

      assert {:ok, %{"toast" => %{"type" => "error"}} = refused} =
               socket(provider, connect, press("ou_demoted", "approve"))

      refute Map.has_key?(refused, "card")
    end

    @tag provider: provider
    test "#{provider}: rejected, revoked, and expired cards turn grey on press and update", %{
      connect: connect,
      provider: provider
    } do
      for status <- ~w(rejected revoked expired) do
        view = Map.merge(@view, %{"status" => status, "decided_by_open_id" => "ou_owner"})

        SystemsRuntime.Test.put_env(
          :salix_im,
          :dreaming_test_answer,
          {:ok,
           %{
             "view" => view,
             "cards" => [
               %{
                 "connect_id" => connect["connect_id"],
                 "message_id" => "om_other",
                 "decided_by_open_id" => "ou_owner"
               }
             ]
           }}
        )

        assert {:ok, %{"card" => %{"data" => card}}} =
                 socket(provider, connect, press("ou_owner", "reject"))

        assert card["header"]["template"] == "grey"
        assert_received {:decide, _request}
        assert_received {:open_api, "PATCH", ["im", "v1", "messages", "om_other"], patch_body}
        assert Jason.decode!(patch_body["content"])["header"]["template"] == "grey"
      end

      approved = Map.merge(@view, %{"status" => "approved", "decided_by_open_id" => "ou_owner"})

      assert :ok =
               DreamingSkillCards.update(
                 connect["tenant_id"],
                 connect["group_id"],
                 connect["connect_id"],
                 "om_api",
                 approved
               )

      assert_received {:open_api, "PATCH", ["im", "v1", "messages", "om_api"], patch_body}
      assert Jason.decode!(patch_body["content"])["header"]["template"] == "green"
    end
  end
end
