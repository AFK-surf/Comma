defmodule SalixIM.QQTaskCardTest do
  use SystemsClock.Case, async: false

  alias SalixIM.ProviderConnects
  alias SalixIM.QQTaskCard
  alias SalixIM.TestSupport.RouterFixture
  alias SalixIM.TestSupport.BanditServer

  defmodule QQStub do
    import Plug.Conn

    def init(test_pid), do: test_pid

    def call(conn, test_pid) do
      {:ok, raw, conn} = read_body(conn)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)

      {status, answer} =
        case conn.path_info do
          ["app", "getAppAccessToken"] ->
            {200, %{"access_token" => "tok", "expires_in" => "7200"}}

          ["v2", _kind, _id, "messages"] ->
            SystemsRuntime.Proc.send(test_pid, {:qq_sent, body})
            {200, %{"id" => "msg_1"}}

          ["users", "@me"] ->
            {200, %{"id" => "bot_1", "username" => "comma-bot"}}

          ["gateway" | _] ->
            {200, %{"url" => "wss://qq.example/gw"}}

          ["v2", "panels"] ->
            {200, %{}}

          _ ->
            {404, %{"code" => 404}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(answer))
    end
  end

  setup do
    prev_api = SystemsRuntime.get_env(:salix_im, :qq_api_base_url)
    prev_token = SystemsRuntime.get_env(:salix_im, :qq_token_url)
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    base = BanditServer.serve_plug!(QQStub, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :qq_api_base_url, base)
    SystemsRuntime.put_env(:salix_im, :qq_token_url, base <> "/app/getAppAccessToken")
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    SalixIM.Provider.QQ.API.reset_token_cache()

    on_exit(fn ->
      if prev_api,
        do: SystemsRuntime.put_env(:salix_im, :qq_api_base_url, prev_api),
        else: SystemsRuntime.delete_env(:salix_im, :qq_api_base_url)

      if prev_token,
        do: SystemsRuntime.put_env(:salix_im, :qq_token_url, prev_token),
        else: SystemsRuntime.delete_env(:salix_im, :qq_token_url)

      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
    end)

    tenant = SalixStore.Ids.new_tenant_id()
    {group, _router} = RouterFixture.group_with_router(tenant)

    {:ok, connect} =
      ProviderConnects.create_qq_im_connect(tenant, group, %{
        "app_id" => "app_qq_card_" <> tenant,
        "app_secret" => "sec_card_1"
      })

    connect = Map.put(connect, "app_secret", "sec_card_1")

    :ok =
      SalixIM.ProviderObservations.upsert_qq_chat(connect, %{
        "chat_id" => "group:g1",
        "message_id" => "m_src",
        "chat_type" => "group"
      })

    %{connect: connect}
  end

  defp deliver_card(connect, status, activity \\ nil) do
    rec = %{
      "conversation_id" => "cnv1_internal_secret_id",
      "conversation_title" => "Quarterly Report",
      "conversation_status" => status,
      "participant_payload" => %{
        "projection" => "qq_task_card",
        "chat_id" => "group:g1"
      },
      "message_metadata" => if(activity, do: %{"qq_task_activity" => activity}, else: %{})
    }

    assert {:ok, %{"participant_receipt" => _}} = QQTaskCard.deliver(connect, rec)
    assert_received {:qq_sent, body}
    body["markdown"]["content"]
  end

  test "renders user-facing Chinese task cards without raw Task ID or mixed English Task", %{
    connect: connect
  } do
    cases = [
      {"active", nil, "任务已接收", "任务已创建，等待 Worker 开始执行。"},
      {"completed", nil, "任务已完成", "任务已完成。"},
      {"failed", nil, "任务失败", "任务未能完成，查看 Router 的说明或发送补充指令。"},
      {"cancelled", nil, "任务已取消", "任务已取消。"},
      {"escalated", nil, "任务需要你处理", "任务遇到阻塞，需要你提供信息或作出决定。查看 Router 的说明。"},
      {"ready_for_review", nil, "任务待确认", "工作结果已进入待确认状态，查看回复并确认下一步。"}
    ]

    for {status, activity, heading, detail} <- cases do
      md = deliver_card(connect, status, activity)
      assert md =~ "## #{heading}"
      assert md =~ "**Quarterly Report**"
      assert md =~ detail
      refute md =~ "Task ID"
      refute md =~ "cnv1_internal_secret_id"
      refute md =~ "Task"
    end
  end

  test "renders localized settings path and workspace terminology for blocked issues", %{
    connect: connect
  } do
    sub_md =
      deliver_card(connect, "active", %{
        "state" => "error",
        "issue" => "subscription_authentication_required"
      })

    assert sub_md =~ "模型订阅需要在“设置 > 模型与 API”中重新授权，任务尚未完成。"
    refute sub_md =~ "Settings > Model & API"
    refute sub_md =~ "Task ID"

    cap_md =
      deliver_card(connect, "active", %{
        "state" => "error",
        "issue" => "insufficient_credits",
        "issue_detail" => %{"exhaustion_scope" => "team_member_cap"}
      })

    assert cap_md =~ "本月团队工作区个人额度已用完，联系组织管理员调整限额。"
    refute cap_md =~ "工作空间"

    pool_md =
      deliver_card(connect, "active", %{
        "state" => "error",
        "issue" => "insufficient_credits",
        "issue_detail" => %{"exhaustion_scope" => "team_pool_exhausted"}
      })

    assert pool_md =~ "组织共享工作区额度池已耗尽，联系组织管理员处理。"
    refute pool_md =~ "工作空间"
  end
end
