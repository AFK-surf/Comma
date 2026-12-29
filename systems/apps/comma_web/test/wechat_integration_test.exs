defmodule CommaWeb.WeChatIntegrationTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo
  import Comma.WorkspaceTestSupport
  import Plug.Conn
  import Plug.Test
  alias SalixIM.{ProviderConnects, ProviderHTTP, WeChatConnects}

  defmodule Provider do
    import Plug.Conn
    def init(opts), do: opts

    def call(%{request_path: "/download"} = conn, _) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :wechat_test_pid),
        :media_download
      )

      if SystemsRuntime.get_env(:comma_web, :wechat_test_hold_media, false) do
        SystemsRuntime.Proc.send(
          SystemsRuntime.fetch_env!(:comma_web, :wechat_test_pid),
          {:media_waiting, SystemsRuntime.Proc.self()}
        )

        SystemsRuntime.Proc.receive do
          :release_media -> :ok
        end
      end

      send_resp(conn, 200, SystemsRuntime.fetch_env!(:comma_web, :wechat_test_media))
    end

    def call(%{request_path: "/upload"} = conn, _) do
      conn
      |> put_resp_header("x-encrypted-param", "uploaded-param")
      |> send_resp(200, "")
    end

    def call(conn, _) do
      conn = fetch_query_params(conn)

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :wechat_test_pid),
        {:provider, conn.request_path, conn.query_params}
      )

      response =
        case conn.request_path do
          "/ilink/bot/get_bot_qrcode" ->
            %{"qrcode" => "test-qr", "qrcode_img_content" => "https://weixin.qq.com/test-qr"}

          "/ilink/bot/get_qrcode_status" ->
            SystemsRuntime.fetch_env!(:comma_web, :wechat_test_response)

          "/ilink/bot/getupdates" ->
            SystemsRuntime.fetch_env!(:comma_web, :wechat_test_updates)

          "/ilink/bot/getuploadurl" ->
            SystemsRuntime.get_env(:comma_web, :wechat_test_upload_url_response, %{
              "ret" => 0,
              "upload_param" => "test-upload-param"
            })

          "/ilink/bot/sendmessage" ->
            {:ok, body, _} = read_body(conn)
            decoded = Jason.decode!(body)

            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:comma_web, :wechat_test_pid),
              {:wechat_reply, get_req_header(conn, "authorization"), decoded}
            )

            if hook = SystemsRuntime.get_env(:comma_web, :wechat_test_send_hook) do
              hook.(decoded)
            end

            SystemsRuntime.get_env(:comma_web, :wechat_test_send_response, %{
              "ret" => 0,
              "message_id" => "18446744073709551615"
            })
        end

      conn
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, Jason.encode!(response))
    end
  end

  defmodule TelegramApi do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _) do
      {:ok, raw, conn} = read_body(conn)

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :wechat_test_pid),
        {:telegram, List.last(conn.path_info), if(raw == "", do: %{}, else: Jason.decode!(raw))}
      )

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"ok" => true, "result" => %{"message_id" => 77}}))
    end
  end

  defmodule Delivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent, payload, opts) do
      test_pid = SystemsRuntime.fetch_env!(:comma_web, :wechat_test_pid)
      source = {agent, opts[:source_message_id]}
      SystemsRuntime.Proc.send(test_pid, {:router_dispatch, source})

      admitted? =
        Agent.get_and_update(
          SystemsRuntime.fetch_env!(:comma_web, :wechat_test_admissions),
          fn seen ->
            {not MapSet.member?(seen, source), MapSet.put(seen, source)}
          end
        )

      if admitted? do
        SystemsRuntime.Proc.send(test_pid, {:router_input, agent, payload, opts})
        {:ok, :created}
      else
        {:ok, :duplicate}
      end
    end
  end

  defmodule Workspace do
    def put_ref(agent, path, ref) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :wechat_test_pid),
        {:published, agent, path, ref}
      )

      {:ok, %{path: path, size: ref.size}}
    end

    def read_upload(_agent, path, _title) do
      {:ok,
       %{
         path: path,
         filename: Path.basename(path),
         data: <<0x89, "PNG", 13, 10, 26, 10, "image bytes">>
       }}
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    keys = [
      {:salix_im, :wechat_api_base_url},
      {:salix_im, :wechat_command_handler},
      {:salix_im, :wechat_cdn_base_url},
      {:salix_im, :agent_workspace_mod},
      {:comma_web, :wechat_test_media},
      {:comma_web, :wechat_test_admissions},
      {:comma_web, :wechat_test_hold_media},
      {:salix_im, :agent_delivery_mod},
      {:comma_web, :wechat_test_pid},
      {:comma_web, :wechat_test_response},
      {:comma_web, :wechat_test_updates},
      {:comma_web, :wechat_test_send_response},
      {:comma_web, :wechat_test_upload_url_response},
      {:comma_web, :wechat_test_send_hook}
    ]

    previous = for {app, key} <- keys, do: {app, key, SystemsRuntime.get_env(app, key)}

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    base = SalixIM.TestSupport.BanditServer.serve_shared_plug!(Provider)
    SystemsRuntime.put_env(:salix_im, :wechat_command_handler, CommaWeb.WeChatCommands)
    SystemsRuntime.put_env(:salix_im, :wechat_api_base_url, base)
    SystemsRuntime.put_env(:salix_im, :wechat_cdn_base_url, base)
    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, Workspace)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, Delivery)
    SystemsRuntime.put_env(:comma_web, :wechat_test_pid, SystemsRuntime.Proc.self())
    admissions = start_supervised!({Agent, fn -> MapSet.new() end})
    SystemsRuntime.put_env(:comma_web, :wechat_test_admissions, admissions)
    SystemsRuntime.put_env(:comma_web, :wechat_test_response, %{"status" => "wait"})

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "wechat-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace =
      user
      |> create_ready_workspace!(%{"name" => "WeChat Test"})
      |> CommaWeb.TestWorkers.with_default_worker!()

    {:ok, session} = Comma.Accounts.create_session(user["id"])
    %{user: user, workspace: workspace, session: session, base: base}
  end

  test "device commands use owner binding and stable choices without waking the Router", c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    connected = poll(c, attempt)

    {:ok, connect} =
      ProviderConnects.get_active_connect_by_id(
        c.workspace["default_group_id"],
        connected["connect_id"],
        "wechat"
      )

    {:ok, token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(
        c.workspace["default_group_id"],
        c.workspace["salix_tenant_id"],
        %{}
      )

    {:ok, _} =
      Comma.Devices.rename(c.user, %{}, c.workspace["id"], token["device_id"], %{
        "name" => "Studio Mac"
      })

    message = fn id, text ->
      %{
        "message_id" => id,
        "message_type" => 1,
        "from_user_id" => "alice",
        "to_user_id" => "bot-1",
        "context_token" => "device-context",
        "item_list" => [%{"type" => 1, "text_item" => %{"text" => text}}]
      }
    end

    assert {:error, :ignored} =
             ProviderHTTP.handle_wechat_update(
               connect,
               Map.put(message.("foreign", "设备列表"), "from_user_id", "mallory")
             )

    refute_received {:wechat_reply, _, _}

    assert {:ok, :queued} =
             ProviderHTTP.handle_wechat_update(connect, message.("device-list", "设备列表"))

    assert_received {:wechat_reply, _, body}
    assert body["msg"]["context_token"] == "device-context"
    text = get_in(body, ["msg", "item_list"]) |> hd() |> get_in(["text_item", "text"])
    assert text =~ "Studio Mac"
    [command] = Regex.run(~r/设备 [A-F0-9]{12} 1/, text)

    quoted_choice =
      message.("device-detail", "1")
      |> put_in(["item_list", Access.at(0), "ref_msg"], %{"svr_id" => "18446744073709551615"})

    assert {:ok, :queued} = ProviderHTTP.handle_wechat_update(connect, quoted_choice)

    assert_received {:wechat_reply, _, detail}
    assert Jason.encode!(detail) =~ "设备操作权限"
    settle_refute_receive({:router_input, _, _, _})

    assert {:ok, :duplicate} =
             ProviderHTTP.handle_wechat_update(connect, message.("device-detail", command))

    refute_received {:wechat_reply, _, _}

    assert {:ok, :queued} =
             ProviderHTTP.handle_wechat_update(connect, message.("device-new-list", "设备列表"))

    assert_received {:wechat_reply, _, _}

    assert {:ok, :queued} =
             ProviderHTTP.handle_wechat_update(connect, message.("device-old-selection", command))

    assert_received {:wechat_reply, _, expired}
    assert Jason.encode!(expired) =~ "已过期"
    api(c.session, :delete, path(c)) |> json(200)
    assert {:error, _} = ProviderHTTP.handle_wechat_update(connect, message.("revoked", command))
    refute_received {:wechat_reply, _, _}
  end

  test "task list command uses the current WeChat binding and opens Comma login", c do
    :ok = CommaWeb.TestConvergence.workspace!(c.workspace["id"])

    {:ok, _task} =
      SalixCluster.TaskSchedules.create_task_conversation(
        c.workspace["default_group_id"],
        c.workspace["router_agent_id"],
        c.workspace["default_worker_agent_id"],
        %{
          "title" => "Review WeChat task panel",
          "content" => "Check the read-only view",
          "client_request_id" => "wechat-tasks-test"
        }
      )

    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    connected = poll(c, attempt)

    {:ok, connect} =
      ProviderConnects.get_active_connect_by_id(
        c.workspace["default_group_id"],
        connected["connect_id"],
        "wechat"
      )

    message = fn id, text ->
      %{
        "message_id" => id,
        "message_type" => 1,
        "from_user_id" => "alice",
        "to_user_id" => "bot-1",
        "context_token" => "task-list-context",
        "item_list" => [%{"type" => 1, "text_item" => %{"text" => text}}]
      }
    end

    assert {:error, :ignored} =
             ProviderHTTP.handle_wechat_update(
               connect,
               Map.put(message.("foreign-task-list", "查看任务列表"), "from_user_id", "mallory")
             )

    refute_received {:wechat_reply, _, _}

    assert {:ok, :queued} =
             ProviderHTTP.handle_wechat_update(connect, message.("task-list", "查看任务列表"))

    assert_received {:wechat_reply, _, body}
    assert body["msg"]["context_token"] == "task-list-context"
    text = get_in(body, ["msg", "item_list"]) |> hd() |> get_in(["text_item", "text"])
    assert text =~ "Review WeChat task panel"
    assert text =~ "请使用 Comma 账号登录"

    origin =
      SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin) |> String.trim_trailing("/")

    [_, url] = Regex.run(~r/\[查看全部任务\]\(([^)]+)\)/u, text)
    assert String.starts_with?(url, origin)
    assert URI.parse(url).path == "/task-panel.html"

    assert URI.decode_query(URI.parse(url).query) == %{
             "group_id" => c.workspace["default_group_id"],
             "workspace_id" => c.workspace["id"]
           }

    refute url =~ "token"
    settle_refute_receive({:router_input, _, %{trusted_origin: %{"source_text" => "查看任务列表"}}, _})

    assert {:ok, :queued} =
             ProviderHTTP.handle_wechat_update(connect, message.("freeform-task-list", "帮我看看任务"))

    settle_receive({:router_input, _, %{trusted_origin: %{"source_text" => "帮我看看任务"}}, _})

    assert api(c.session, :delete, path(c)) |> json(200) == %{"disconnected" => true}

    assert {:error, _} =
             ProviderHTTP.handle_wechat_update(connect, message.("revoked-task-list", "/tasks"))

    refute_received {:wechat_reply, _, _}
  end

  test "QR pairing authorizes one sender, routes official item text and disconnects", c do
    path = path(c)
    assert api(c.session, :get, path) |> json(200) == %{"connection" => nil, "pending" => nil}
    attempt = api(c.session, :post, path <> "/connect", %{}) |> json(201)
    refute attempt["connection_active"]
    assert attempt["qrcode_url"] == "https://weixin.qq.com/test-qr"
    SystemsRuntime.put_env(:comma_web, :wechat_test_response, %{"status" => "need_verifycode"})
    assert poll(c, attempt)["login_status"] == "need_verifycode"
    confirm(c)

    connected =
      api(c.session, :post, path <> "/connect/poll", %{
        "attempt_id" => attempt["connect_id"],
        "verify_code" => "123456"
      })
      |> json(200)

    assert connected["connection_active"]
    refute Jason.encode!(connected) =~ "private-test-token"
    assert_received {:provider, "/ilink/bot/get_qrcode_status", %{"verify_code" => "123456"}}

    {:ok, connect} =
      ProviderConnects.get_active_connect_by_id(
        c.workspace["default_group_id"],
        connected["connect_id"],
        "wechat"
      )

    message = %{
      "message_id" => "in-1",
      "message_type" => 1,
      "from_user_id" => "alice",
      "to_user_id" => "bot-1",
      "context_token" => "ctx-1",
      "item_list" => [%{"type" => 1, "text_item" => %{"text" => "hello from WeChat"}}]
    }

    assert {:error, :ignored} =
             ProviderHTTP.handle_wechat_update(connect, %{message | "from_user_id" => "mallory"})

    SystemsRuntime.put_env(:comma_web, :wechat_test_updates, %{
      "msgs" => [message],
      "get_updates_buf" => "cursor-1"
    })

    assert {:ok, :polled} = SalixIM.ProviderRuntime.poll_connect(connect)
    settle_receive({:router_input, router, payload, _})
    assert inspect(payload) =~ "hello from WeChat"
    assert {:ok, :duplicate} = ProviderHTTP.handle_wechat_update(connect, message)

    assert {:ok, _} =
             SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
               "connect_id" => connected["connect_id"],
               "params" => %{"text" => "reply from Comma"}
             })

    assert_received {:wechat_reply, ["Bearer private-test-token"], reply}
    assert reply["msg"]["to_user_id"] == "alice"
    assert reply["msg"]["context_token"] == "ctx-1"

    assert reply["msg"]["item_list"] == [
             %{"type" => 1, "text_item" => %{"text" => "reply from Comma"}}
           ]

    {:ok, polled} =
      ProviderConnects.fetch_im_connect(connect["group_id"], connect["connect_id"])

    assert polled["updates_buf"] == "cursor-1"
    assert polled["latest_context_token"] == "ctx-1"

    for invalid <- [[], %{"ret" => 42, "get_updates_buf" => "must-not-commit"}] do
      SystemsRuntime.put_env(:comma_web, :wechat_test_updates, invalid)
      assert {:error, _} = SalixIM.ProviderRuntime.poll_connect(polled)

      {:ok, after_error} =
        ProviderConnects.fetch_im_connect(connect["group_id"], connect["connect_id"])

      assert after_error["updates_buf"] == "cursor-1"
      assert after_error["latest_context_token"] == "ctx-1"
    end

    assert api(c.session, :delete, path) |> json(200) == %{"disconnected" => true}

    assert {:error, _} =
             ProviderHTTP.handle_wechat_update(connect, %{message | "message_id" => "in-2"})
  end

  test "authorized media ingress decrypts into Router attachments; duplicates and other peers do not fetch",
       c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    connected = poll(c, attempt)

    {:ok, connect} =
      ProviderConnects.get_active_connect_by_id(
        c.workspace["default_group_id"],
        connected["connect_id"],
        "wechat"
      )

    body = <<0x89, "PNG", 13, 10, 26, 10, "image bytes">>
    key = "0123456789abcdef"
    pad = 16 - rem(byte_size(body), 16)
    cipher = :crypto.crypto_one_time(:aes_128_ecb, key, body <> :binary.copy(<<pad>>, pad), true)
    SystemsRuntime.put_env(:comma_web, :wechat_test_media, cipher)

    message = %{
      "message_id" => "media-1",
      "message_type" => 1,
      "from_user_id" => "alice",
      "to_user_id" => "bot-1",
      "context_token" => "ctx-media",
      "item_list" => [
        %{
          "type" => 2,
          "image_item" => %{
            "media" => %{
              "encrypt_query_param" => "private-query",
              "aes_key" => Base.encode64(key)
            }
          }
        }
      ]
    }

    assert {:error, :ignored} =
             ProviderHTTP.handle_wechat_update(connect, %{message | "from_user_id" => "mallory"})

    refute_received :media_download
    assert {:ok, _} = ProviderHTTP.handle_wechat_update(connect, message)
    assert_received :media_download
    assert_received {:published, agent, media_path, ref}
    assert {:ok, ^body} = SalixStore.Blob.get(agent, ref)
    settle_receive({:router_input, ^agent, payload, _})
    assert inspect(payload) =~ media_path
    refute inspect(payload) =~ "private-query"
    refute inspect(payload) =~ Base.encode64(key)
    assert {:ok, :duplicate} = ProviderHTTP.handle_wechat_update(connect, message)
    refute_received :media_download
    api(c.session, :delete, path(c)) |> json(200)

    assert {:error, _} =
             ProviderHTTP.handle_wechat_update(connect, %{message | "message_id" => "media-2"})

    refute_received :media_download
  end

  test "a late poller cannot duplicate admission or regress a successor's cursor and context",
       c do
    connect = ordered_pair(c)
    first = SystemsRuntime.Task.async(fn -> SalixIM.ProviderRuntime.poll_connect(connect) end)
    settle_receive({:media_waiting, downloader})
    settle_receive({:provider, "/ilink/bot/getupdates", _})

    try do
      expire_poll_lease(connect)
      SystemsRuntime.put_env(:comma_web, :wechat_test_hold_media, false)
      assert {:ok, :polled} = SalixIM.ProviderRuntime.poll_connect(connect)
      assert_ordered_admissions()
      assert_finished_pair(connect)
      refute_received {:provider, "/ilink/bot/getupdates", _}
    after
      SystemsRuntime.Proc.send(downloader, :release_media)
    end

    assert {:ok, :superseded} = SystemsRuntime.Task.await(first, :infinity)
    # Both pollers use the same log identity, so only one dispatch survives.
    dispatches = drain_dispatches([])

    assert Enum.count(dispatches, fn {_agent, id} -> String.ends_with?(id, ":ordered-image") end) ==
             1

    settle_refute_receive({:router_input, _, _, _}, 20)
    assert_finished_pair(connect)
  end

  test "foreign workspace owner cannot read or mutate a QR connection", c do
    {:ok, other} =
      Comma.Accounts.create_user(%{
        "email" => "other-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, session} = Comma.Accounts.create_session(other["id"])

    for {method, suffix, body} <- [
          {:get, "", nil},
          {:post, "/connect", %{}},
          {:post, "/connect/poll", %{"attempt_id" => "x"}},
          {:delete, "", nil}
        ] do
      response = api(session, method, path(c) <> suffix, body)
      assert response.status in [403, 404]
    end

    refute_received {:provider, _, _}
  end

  test "foreign bot conflict preserves the working connection", c do
    old = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    assert poll(c, old)["connection_active"]

    assert :ok =
             SalixIM.ProviderIdentity.reserve(
               {"wechat", "foreign-bot"},
               "other-tenant",
               "other-group",
               "other-connect"
             )

    replacement = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)

    SystemsRuntime.put_env(:comma_web, :wechat_test_response, %{
      "status" => "confirmed",
      "bot_token" => "other-token",
      "ilink_bot_id" => "foreign-bot",
      "ilink_user_id" => "alice",
      "baseurl" => c.base
    })

    api(c.session, :post, path(c) <> "/connect/poll", %{"attempt_id" => replacement["connect_id"]})
    |> json(409)

    state = api(c.session, :get, path(c)) |> json(200)
    assert state["connection"]["connect_id"] == old["connect_id"]
    assert state["connection"]["connection_active"]
    assert state["pending"]["status"] == "prepared"

    key =
      SalixStore.Keys.ctl_im_connect(c.workspace["default_group_id"], replacement["connect_id"])

    assert {:ok, _} = SalixStore.CasRecord.update(key, &Map.put(&1, "expires_at", 0))

    assert :ok =
             SalixIM.ProviderIdentity.release_provider("wechat", "foreign-bot", "other-connect")

    assert poll(c, replacement)["connection_active"]
  end

  test "polled index write failure on replacement preserves the working connection", c do
    old = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    assert poll(c, old)["connection_active"]

    replacement = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)

    SystemsRuntime.put_env(:comma_web, :wechat_test_response, %{
      "status" => "confirmed",
      "bot_token" => "replacement-token",
      "ilink_bot_id" => "replacement-bot",
      "ilink_user_id" => "alice",
      "baseurl" => c.base
    })

    index_key = SalixStore.Keys.ctl_im_polled_connect(replacement["connect_id"])
    :ok = SalixStore.S3.Fake.set_fault({:fail, 503, :put, index_key})

    resp =
      api(c.session, :post, path(c) <> "/connect/poll", %{
        "attempt_id" => replacement["connect_id"]
      })

    assert resp.status in [500, 502, 503]

    state = api(c.session, :get, path(c)) |> json(200)
    assert state["connection"]["connect_id"] == old["connect_id"]
    assert state["connection"]["connection_active"]
    assert state["pending"]["connect_id"] == replacement["connect_id"]
    assert state["pending"]["status"] == "prepared"
  end

  test "replacement activation does not re-read the polled index after retiring the old connection",
       c do
    old = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    assert poll(c, old)["connection_active"]

    replacement = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)

    SystemsRuntime.put_env(:comma_web, :wechat_test_response, %{
      "status" => "confirmed",
      "bot_token" => "replacement-token-2",
      "ilink_bot_id" => "replacement-bot-2",
      "ilink_user_id" => "alice",
      "baseurl" => c.base
    })

    # Verify replacement activation only checks the polled index once (before retiring old)
    # and never performs a second index read inside WeChatConnects.activate(..., indexed: true).
    index_key = SalixStore.Keys.ctl_im_polled_connect(replacement["connect_id"])
    :ok = SalixStore.S3.Fake.reset_read_log()

    assert poll(c, replacement)["connection_active"]
    assert Enum.count(SalixStore.S3.Fake.read_log(), &(&1 == {:get, index_key})) == 1
    assert {:ok, _} = SalixStore.CasRecord.get(index_key)

    # Direct WeChatConnects.activate(..., indexed: true) also succeeds with GET 503 armed on index_key.
    :ok = SalixStore.S3.Fake.set_fault({:fail, 503, :get, index_key})

    assert {:ok, _} =
             SalixIM.WeChatConnects.activate(
               c.workspace["salix_tenant_id"],
               c.workspace["default_group_id"],
               replacement["connect_id"],
               indexed: true
             )

    assert {:error, _} = SalixStore.S3.get(index_key)
  end

  test "provider redirect cannot send login credentials to another origin", c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)

    SystemsRuntime.put_env(:comma_web, :wechat_test_response, %{
      "status" => "scaned_but_redirect",
      "redirect_host" => "attacker.example"
    })

    api(c.session, :post, path(c) <> "/connect/poll", %{"attempt_id" => attempt["connect_id"]})
    |> json(502)

    {:ok, rec} =
      WeChatConnects.fetch(
        c.workspace["salix_tenant_id"],
        c.workspace["default_group_id"],
        attempt["connect_id"]
      )

    assert rec["status"] == "pending"
  end

  test "an expired session is not a ready reminder target", c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    id = poll(c, attempt)["connect_id"]
    group = c.workspace["default_group_id"]
    {:ok, connect} = ProviderConnects.get_active_connect_by_id(group, id, "wechat")

    targets = fn ->
      CommaWeb.ProactiveDelivery.personal_targets(c.workspace, c.user["id"])
    end

    assert [%{"provider" => "wechat", "ready" => false}] = targets.()

    # The sender trims the token, so a blank token is no reply context.
    key = SalixStore.Keys.ctl_im_connect(group, id)

    assert {:ok, _} =
             SalixStore.CasRecord.update(key, &Map.put(&1, "latest_context_token", "   "))

    assert [%{"provider" => "wechat", "ready" => false}] = targets.()

    assert {:ok, _} =
             ProviderHTTP.handle_wechat_update(connect, %{
               "message_id" => "in-ready",
               "message_type" => 1,
               "from_user_id" => "alice",
               "to_user_id" => "bot-1",
               "context_token" => "ctx-ready",
               "item_list" => [%{"type" => 1, "text_item" => %{"text" => "hello"}}]
             })

    settle_receive({:router_input, router, _, _})
    assert [%{"provider" => "wechat", "ready" => true}] = targets.()

    SystemsRuntime.put_env(:comma_web, :wechat_test_send_response, %{"errcode" => -14})

    assert {:error, _} =
             SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
               "connect_id" => id,
               "params" => %{"text" => "reminder"}
             })

    assert %{"status" => "error", "latest_context_token" => "ctx-ready"} = reload_connect(connect)
    assert [%{"provider" => "wechat", "ready" => false}] = targets.()
  end

  test "sendmessage prepare failed clears expired context_token without disconnecting and recovers on new inbound context",
       c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    id = poll(c, attempt)["connect_id"]
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    {:ok, connect} = ProviderConnects.get_active_connect_by_id(group, id, "wechat")

    targets = fn ->
      CommaWeb.ProactiveDelivery.personal_targets(c.workspace, c.user["id"])
    end

    for {errmsg, token, event_id} <- [
          {"prepare failed", "ctx-text-1", "in-text-1"},
          {"prepare_failed", "ctx-text-2", "in-text-2"}
        ] do
      assert :ok = ProviderConnects.update_wechat_im_context(group, id, token, event_id)
      assert [%{"provider" => "wechat", "ready" => true}] = targets.()

      SystemsRuntime.put_env(:comma_web, :wechat_test_send_response, %{
        "ret" => -2,
        "errmsg" => errmsg
      })

      assert {:error, error} =
               SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
                 "connect_id" => id,
                 "params" => %{"text" => "proactive reminder"}
               })

      assert error =~ "errcode=-2"
      assert error =~ errmsg

      current = reload_connect(connect)
      assert current["status"] == "connected"
      refute Map.has_key?(current, "last_error")
      refute Map.has_key?(current, "latest_context_token")
      refute Map.has_key?(current, "latest_context_message_id")
      assert [%{"provider" => "wechat", "ready" => false}] = targets.()
    end

    # Media send path (reply_image sendmessage stage) also clears expired context_token.
    assert :ok = ProviderConnects.update_wechat_im_context(group, id, "ctx-img", "in-img")
    assert [%{"provider" => "wechat", "ready" => true}] = targets.()

    SystemsRuntime.put_env(:comma_web, :wechat_test_send_response, %{
      "ret" => -2,
      "errmsg" => "prepare failed"
    })

    assert {:error, error} =
             SalixIM.Provider.call_api(router, "wechat", "wechat.reply_image", %{
               "connect_id" => id,
               "params" => %{"path" => "/tmp/chart.png"}
             })

    assert error =~ "errcode=-2"
    current = reload_connect(connect)
    assert current["status"] == "connected"
    refute Map.has_key?(current, "last_error")
    refute Map.has_key?(current, "latest_context_token")
    refute Map.has_key?(current, "latest_context_message_id")
    assert [%{"provider" => "wechat", "ready" => false}] = targets.()

    # Subsequent inbound context update restores readiness without re-scanning.
    assert :ok =
             ProviderConnects.update_wechat_im_context(group, id, "ctx-recovered", "in-recovered")

    assert [%{"provider" => "wechat", "ready" => true}] = targets.()
  end

  test "a closed reply window reminds the owner elsewhere without the text, and no Loop pauses",
       c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    id = poll(c, attempt)["connect_id"]
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    now_ms = SystemsClock.system_time(:millisecond)
    {:ok, session} = ProviderConnects.agent_group_router_session_id(router, group)

    SystemsRuntime.Test.put_env(
      :salix_im,
      :telegram_api_base_url,
      SalixIM.TestSupport.BanditServer.serve_shared_plug!(TelegramApi)
    )

    assert {:ok, loop} =
             SalixStore.Loops.create(%{
               "id" => "loop-#{SystemsRuntime.Proc.unique_integer([:positive])}",
               "tenant_id" => c.workspace["salix_tenant_id"],
               "group_id" => group,
               "agent_id" => router,
               "session_id" => session,
               "name" => "Daily numbers",
               "trigger" => %{"type" => "event"},
               "status" => "active",
               "elf_sha256" => String.duplicate("a", 64),
               "elf_path" => "/loops/numbers.elf",
               "config" => %{},
               "run_count" => 0,
               "incarnation" => 0,
               "restart_count" => 0,
               "notify_window_count" => 0,
               "created_at" => now_ms,
               "updated_at" => now_ms
             })

    # The Loop's result is in the Router's inbox before any chat hears of it.
    report = fn text, dedup ->
      SalixAgent.Loops.Capabilities.deliver_notification(loop, text, dedup)
    end

    assert {:ok, %{"status" => "queued"}} = report.("revenue 88123", "run-1")

    refuse = fn token ->
      :ok = ProviderConnects.update_wechat_im_context(group, id, token, "in-" <> token)

      SystemsRuntime.put_env(:comma_web, :wechat_test_send_response, %{
        "ret" => -2,
        "errmsg" => "prepare failed"
      })

      assert {:error, _} =
               SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
                 "connect_id" => id,
                 "params" => %{"text" => "revenue 88123"}
               })

      [job] = all_enqueued(worker: CommaWeb.WeChatReplyWindow)
      refute inspect(job.args) =~ "88123"
      Comma.Repo.delete!(job)
      job.args
    end

    # No other chat is bound: nobody is written to.
    args = refuse.("ctx-1")

    # The same window closing again while a reminder waits adds no second one.
    for _ <- 1..2, do: {:ok, _job} = CommaWeb.WeChatReplyWindow.reply_window_closed(group, id)
    assert [job] = all_enqueued(worker: CommaWeb.WeChatReplyWindow)
    Comma.Repo.delete!(job)
    assert :ok = perform_job(CommaWeb.WeChatReplyWindow, args)
    refute_received {:telegram, _method, _params}

    bind_telegram(c)
    args = refuse.("ctx-2")

    # A second try in the closed window reminds nobody again.
    assert {:error, _} =
             SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
               "connect_id" => id,
               "params" => %{"text" => "revenue 88123"}
             })

    assert all_enqueued(worker: CommaWeb.WeChatReplyWindow) == []

    assert :ok = perform_job(CommaWeb.WeChatReplyWindow, args)
    assert_received {:telegram, "sendMessage", sent}
    assert to_string(sent["chat_id"]) == "42001"
    assert sent["text"] =~ "WeChat"
    refute inspect(sent) =~ "88123"

    # The owner wrote again before the job ran: nothing to remind of.
    args = refuse.("ctx-3")
    :ok = ProviderConnects.update_wechat_im_context(group, id, "ctx-4", "in-4")
    assert :ok = perform_job(CommaWeb.WeChatReplyWindow, args)
    refute_received {:telegram, "sendMessage", _params}

    # The Loop never noticed, and reports on.
    assert {:ok, %{"status" => "active"} = running} = SalixStore.Loops.get(loop["id"])
    refute running["paused_reason"]

    assert {:ok, %{"status" => "queued"}} = report.("revenue 90001", "run-2")
    # What it reported before is still in the inbox.
    assert {:ok, %{"status" => "duplicate"}} = report.("revenue 88123", "run-1")
  end

  defp bind_telegram(c) do
    tenant = c.workspace["salix_tenant_id"]
    group = c.workspace["default_group_id"]

    {:ok, connect} =
      ProviderConnects.ensure_managed_telegram_im_connect(tenant, group, %{
        "bot_token" => "test-telegram-token",
        "telegram_user_id" => "42001"
      })

    {:ok, _} =
      Comma.TelegramLinks.put_managed_link(
        c.user["id"],
        c.workspace["id"],
        %{"id" => "42001", "username" => "lin"},
        connect["connect_id"]
      )

    :ok =
      ProviderConnects.activate_managed_telegram_im_connect(tenant, group, connect["connect_id"])
  end

  test "sendmessage prepare failed does not clear a newer context_token written concurrently",
       c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    id = poll(c, attempt)["connect_id"]
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    {:ok, connect} = ProviderConnects.get_active_connect_by_id(group, id, "wechat")

    assert :ok = ProviderConnects.update_wechat_im_context(group, id, "ctx-old", "in-old")

    SystemsRuntime.put_env(:comma_web, :wechat_test_send_hook, fn _body ->
      assert :ok = ProviderConnects.update_wechat_im_context(group, id, "ctx-new", "in-new")
    end)

    SystemsRuntime.put_env(:comma_web, :wechat_test_send_response, %{
      "ret" => -2,
      "errmsg" => "prepare failed"
    })

    assert {:error, error} =
             SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
               "connect_id" => id,
               "params" => %{"text" => "stale attempt"}
             })

    assert error =~ "errcode=-2"
    current = reload_connect(connect)
    assert current["status"] == "connected"
    assert current["latest_context_token"] == "ctx-new"
    assert current["latest_context_message_id"] == "in-new"
  end

  test "non-matching -2 errors and getuploadurl prepare failed preserve latest_context_token",
       c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    id = poll(c, attempt)["connect_id"]
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    {:ok, connect} = ProviderConnects.get_active_connect_by_id(group, id, "wechat")

    assert :ok = ProviderConnects.update_wechat_im_context(group, id, "ctx-keep", "in-keep")

    for errmsg <- ["", "rate limit"] do
      SystemsRuntime.put_env(:comma_web, :wechat_test_send_response, %{
        "ret" => -2,
        "errmsg" => errmsg
      })

      assert {:error, _} =
               SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
                 "connect_id" => id,
                 "params" => %{"text" => "hello"}
               })

      current = reload_connect(connect)
      assert current["status"] == "connected"
      assert current["latest_context_token"] == "ctx-keep"
      assert current["latest_context_message_id"] == "in-keep"
    end

    SystemsRuntime.put_env(:comma_web, :wechat_test_upload_url_response, %{
      "ret" => -2,
      "errmsg" => "prepare failed"
    })

    assert {:error, error} =
             SalixIM.Provider.call_api(router, "wechat", "wechat.reply_image", %{
               "connect_id" => id,
               "params" => %{"path" => "/tmp/chart.png"}
             })

    assert error =~ "getuploadurl"
    current = reload_connect(connect)
    assert current["status"] == "connected"
    assert current["latest_context_token"] == "ctx-keep"
    assert current["latest_context_message_id"] == "in-keep"
  end

  test "poll advancement and duplicate replay do not resurrect a cleared expired context_token until a new inbound message arrives",
       c do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    id = poll(c, attempt)["connect_id"]
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    {:ok, connect} = ProviderConnects.get_active_connect_by_id(group, id, "wechat")

    targets = fn ->
      CommaWeb.ProactiveDelivery.personal_targets(c.workspace, c.user["id"])
    end

    msg_e = %{
      "message_id" => "in-poll-1",
      "message_type" => 1,
      "from_user_id" => "alice",
      "to_user_id" => "bot-1",
      "context_token" => "ctx-poll-1",
      "item_list" => [%{"type" => 1, "text_item" => %{"text" => "first inbound"}}]
    }

    # 1. prepare_wechat_poll installs ctx-poll-1; sendmessage prepare failed clears it
    # before advance_wechat_poll runs; advancing the poll must not write ctx-poll-1 back.
    assert {:ok, admitted} = ProviderConnects.admit_wechat_poll(connect, [msg_e], "cursor-poll-1")

    assert {:ok, :queued} =
             ProviderHTTP.handle_wechat_update(admitted, msg_e,
               poll_revision: admitted["wechat_poll_revision"]
             )

    settle_receive({:router_input, ^router, _, _})
    assert reload_connect(connect)["latest_context_token"] == "ctx-poll-1"

    SystemsRuntime.put_env(:comma_web, :wechat_test_send_response, %{
      "ret" => -2,
      "errmsg" => "prepare failed"
    })

    assert {:error, _} =
             SalixIM.Provider.call_api(router, "wechat", "wechat.reply_text", %{
               "connect_id" => id,
               "params" => %{"text" => "proactive after prepare"}
             })

    refute Map.has_key?(reload_connect(connect), "latest_context_token")

    assert {:ok, advanced} = ProviderConnects.advance_wechat_poll(admitted)
    assert advanced["updates_buf"] == "cursor-poll-1"
    refute Map.has_key?(advanced, "latest_context_token")
    refute Map.has_key?(advanced, "latest_context_message_id")
    assert [%{"provider" => "wechat", "ready" => false}] = targets.()

    # 2. A replayed duplicate of msg_e via ProviderRuntime.poll_connect returns :duplicate
    # and advances the poll without resurrecting the dead context_token.
    SystemsRuntime.put_env(:comma_web, :wechat_test_updates, %{
      "ret" => 0,
      "msgs" => [msg_e],
      "get_updates_buf" => "cursor-poll-1-dup"
    })

    assert {:ok, :polled} = SalixIM.ProviderRuntime.poll_connect(advanced)
    after_dup = reload_connect(connect)
    assert after_dup["updates_buf"] == "cursor-poll-1-dup"
    assert after_dup["status"] == "connected"
    refute Map.has_key?(after_dup, "latest_context_token")
    refute Map.has_key?(after_dup, "latest_context_message_id")
    assert [%{"provider" => "wechat", "ready" => false}] = targets.()

    # 3. A genuinely new inbound message E2 installs ctx-poll-2 and restores readiness.
    msg_e2 = %{
      msg_e
      | "message_id" => "in-poll-2",
        "context_token" => "ctx-poll-2",
        "item_list" => [%{"type" => 1, "text_item" => %{"text" => "second inbound"}}]
    }

    SystemsRuntime.put_env(:comma_web, :wechat_test_updates, %{
      "ret" => 0,
      "msgs" => [msg_e2],
      "get_updates_buf" => "cursor-poll-2"
    })

    assert {:ok, :polled} = SalixIM.ProviderRuntime.poll_connect(after_dup)
    settle_receive({:router_input, ^router, _, _})
    after_new = reload_connect(connect)
    assert after_new["updates_buf"] == "cursor-poll-2"
    assert after_new["latest_context_token"] == "ctx-poll-2"
    assert after_new["latest_context_message_id"] == "in-poll-2"
    assert [%{"provider" => "wechat", "ready" => true}] = targets.()
  end

  defp ordered_pair(c) do
    attempt = api(c.session, :post, path(c) <> "/connect", %{}) |> json(201)
    confirm(c)
    connected = poll(c, attempt)

    {:ok, connect} =
      ProviderConnects.get_active_connect_by_id(
        c.workspace["default_group_id"],
        connected["connect_id"],
        "wechat"
      )

    body = <<0x89, "PNG", 13, 10, 26, 10, "image bytes">>
    key = "0123456789abcdef"
    pad = 16 - rem(byte_size(body), 16)
    cipher = :crypto.crypto_one_time(:aes_128_ecb, key, body <> :binary.copy(<<pad>>, pad), true)
    SystemsRuntime.put_env(:comma_web, :wechat_test_media, cipher)
    SystemsRuntime.put_env(:comma_web, :wechat_test_hold_media, true)

    image = %{
      "message_id" => "ordered-image",
      "message_type" => 1,
      "from_user_id" => "alice",
      "to_user_id" => "bot-1",
      "context_token" => "ctx-image",
      "item_list" => [
        %{
          "type" => 2,
          "image_item" => %{
            "media" => %{
              "encrypt_query_param" => "private-query",
              "aes_key" => Base.encode64(key)
            }
          }
        }
      ]
    }

    text = %{
      image
      | "message_id" => "ordered-text",
        "context_token" => "ctx-text",
        "item_list" => [%{"type" => 1, "text_item" => %{"text" => "what is in this image?"}}]
    }

    SystemsRuntime.put_env(:comma_web, :wechat_test_updates, %{
      "ret" => 0,
      "msgs" => [image, text],
      "get_updates_buf" => "after-image-and-text"
    })

    connect
  end

  defp reload_connect(connect) do
    {:ok, current} =
      ProviderConnects.get_active_connect_by_id(
        connect["group_id"],
        connect["connect_id"],
        "wechat"
      )

    current
  end

  defp expire_poll_lease(connect) do
    key = SalixStore.Keys.ctl_im_wechat_poll_lease(connect["connect_id"])

    assert {:ok, lease} =
             SalixStore.Lease.acquire(key, "test-takeover",
               now: SystemsClock.system_time(:millisecond) + 60_000
             )

    :ok = SalixStore.Lease.release(lease)
  end

  defp assert_ordered_admissions do
    settle_receive({:router_input, _, image, _})
    assert image.trusted_origin["provider_context"]["event_id"] == "ordered-image"
    settle_receive({:router_input, _, text, _})
    assert text.trusted_origin["provider_context"]["event_id"] == "ordered-text"
  end

  defp assert_finished_pair(connect) do
    current = reload_connect(connect)
    assert current["updates_buf"] == "after-image-and-text"
    assert current["latest_context_token"] == "ctx-text"
    assert current["latest_context_message_id"] == "ordered-text"
    refute current["pending_wechat_poll"]
  end

  defp drain_dispatches(acc) do
    SystemsRuntime.Proc.receive do
      {:router_dispatch, source} -> drain_dispatches([source | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp confirm(_c),
    do:
      SystemsRuntime.put_env(:comma_web, :wechat_test_response, %{
        "status" => "confirmed",
        "bot_token" => "private-test-token",
        "ilink_bot_id" => "bot-1",
        "ilink_user_id" => "alice"
      })

  defp poll(c, attempt),
    do:
      api(c.session, :post, path(c) <> "/connect/poll", %{"attempt_id" => attempt["connect_id"]})
      |> json(200)

  defp path(c), do: "/v1/comma/workspaces/#{c.workspace["id"]}/integrations/wechat"

  defp api(session, method, path, body \\ nil) do
    conn =
      if body,
        do:
          conn(method, path, Jason.encode!(body))
          |> put_req_header("content-type", "application/json"),
        else: conn(method, path)

    conn
    |> put_req_header("authorization", "Bearer #{session["token"]}")
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp json(conn, status) do
    assert conn.status == status, conn.resp_body
    Jason.decode!(conn.resp_body)
  end
end
