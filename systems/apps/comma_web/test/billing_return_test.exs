defmodule CommaWeb.BillingReturnTest do
  use SystemsClock.Case, async: false
  import Plug.Conn
  import Plug.Test

  test "the signed-in account language overrides the browser on billing returns" do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "billing@example.com"})
    {:ok, _} = Comma.Accounts.update_user(user["id"], %{"locale" => "zh-CN"})
    {:ok, session} = Comma.Accounts.create_session(user["id"])

    response =
      conn(:get, "/v1/comma/billing/stripe/checkout/return?environment=prod")
      |> put_req_header("accept-language", "en")
      |> put_req_header("cookie", "#{CommaWeb.SessionCookie.cookie_name()}=#{session["token"]}")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert response.status == 200
    assert response.resp_body =~ ~s(lang="zh-Hans")
    assert response.resp_body =~ "支付成功"
  end

  test "billing localizes each status without changing the return URL or CSP" do
    for {status, title} <- [
          {"success", "支付成功"},
          {"cancel", "已取消结账"},
          {"portal", "账单已更新"},
          {"subscription", "订阅已更新"}
        ] do
      response =
        conn(:get, "/v1/comma/billing/stripe/checkout/return?environment=prod&status=#{status}")
        |> put_req_header("accept-language", "en;q=0.1, zh;q=0.8")
        |> CommaWeb.Router.call(CommaWeb.Router.init([]))

      assert response.status == 200
      assert response.resp_body =~ title
      assert response.resp_body =~ "生产环境"

      assert response.resp_body =~
               ~s(id="comma-return" data-auto-return="true" href="comma://billing/return?status=#{status}")

      assert get_resp_header(response, "content-security-policy") == [
               CommaWeb.AppReturnPage.content_security_policy()
             ]
    end
  end

  test "provider return controls preserve manual close and automatic return" do
    client = %{name: "Comma", environment: "Production"}

    failure =
      CommaWeb.TelegramCallbackPage.render(
        client,
        "comma://return",
        false,
        :invalid_linear_install_attempt,
        "Linear",
        "zh"
      )

    assert failure =~ "请求已过期"
    assert failure =~ "设置 → 频道"
    assert failure =~ ~s(data-auto-return="false")
    assert failure =~ ~s(id="comma-close")
    success = CommaWeb.TelegramCallbackPage.render(client, "comma://return", true, nil)
    assert success =~ "Telegram connected"
    assert success =~ ~s(data-auto-return="true")
  end
end
