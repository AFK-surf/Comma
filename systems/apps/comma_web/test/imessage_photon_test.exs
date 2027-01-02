defmodule CommaWeb.IMessagePhotonTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  import Comma.WorkspaceTestSupport
  import Plug.Conn
  import Plug.Test

  alias Comma.IMessageLinks
  alias CommaWeb.{IMessageIntegration, IMessagePhotonRuntime}
  alias SalixIM.{PhotonDeliveryGuard, PhotonIMessage}

  @webhook_secret "whsec_" <> Base.encode64("photon webhook test secret")
  @webhook_id "evt-photon-test"
  @project "pho_prj_00000000000000000000000001"
  @alice "+15550100"
  @line "+15559990000"
  @alice_user "pho_usr_0000000000000000000000alice"
  @agent_user "pho_usr_0000000000000000000000agent"
  @space "pho_spc_000000000000000000000000001"

  # Scripted Photon REST API. Paths are relative to /v1/projects/<project>.
  defmodule Photon do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _) do
      prefix = "/v1/projects/pho_prj_00000000000000000000000001"

      if get_req_header(conn, "authorization") == ["Bearer pho_sk_test"] do
        {:ok, body, conn} = read_body(conn)
        conn = conn |> fetch_query_params() |> assign(:request_body, body)
        path = String.replace_prefix(conn.request_path, prefix, "")
        notify({:photon, conn.method, path, body, get_req_header(conn, "idempotency-key")})
        respond(conn, conn.method, path)
      else
        send_resp(conn, 401, "")
      end
    end

    defp respond(conn, "GET", "/platforms/imessage"),
      do: json(conn, 200, %{"mode" => setting(:photon_test_mode, "shared")})

    defp respond(conn, "GET", "/platforms/resources") do
      notify({:photon_resources, conn.query_params})
      json(conn, 200, %{"resources" => setting(:photon_test_resources, [])})
    end

    defp respond(conn, "POST", "/users"),
      do: json(conn, 200, %{"id" => "pho_usr_0000000000000000000000alice"})

    defp respond(conn, "POST", "/platforms/imessage/assignments") do
      if setting(:photon_test_assignments, []) == [] do
        json(conn, 201, %{
          "assignmentId" => "asg-1",
          "assignedPhoneNumber" => "+15559990000",
          "handle" => "+15550100",
          "platform" => "imessage"
        })
      else
        json(conn, 409, %{"code" => "ASSIGNMENT_EXISTS"})
      end
    end

    defp respond(conn, "GET", "/platforms/imessage/assignments"),
      do: json(conn, 200, %{"assignments" => setting(:photon_test_assignments, [])})

    defp respond(conn, "DELETE", "/platforms/imessage/assignments/" <> _id),
      do: json(conn, 200, %{"assignmentId" => "asg-1"})

    defp respond(conn, "GET", "/messages") do
      notify({:photon_list, conn.query_params})

      if delay_ms = setting(:photon_test_list_delay_ms, nil) do
        SystemsClock.sleep(delay_ms)
      end

      items =
        cond do
          conn.query_params["direction"] == "sent" ->
            setting(:photon_test_sent, [])

          is_nil(conn.query_params["direction"]) and
              is_list(setting(:photon_test_space_messages, nil)) ->
            setting(:photon_test_space_messages, [])

          true ->
            setting(:photon_test_received, [])
        end

      case setting(:photon_test_list_status, 200) do
        200 -> json(conn, 200, %{"items" => items})
        status -> json(conn, status, %{"code" => "UPSTREAM_FAILURE"})
      end
    end

    # Messages a reply, a reaction or a quote can name.
    defp respond(conn, "GET", "/messages/" <> id) do
      space = "pho_spc_000000000000000000000000001"
      agent = "pho_usr_0000000000000000000000agent"
      alice = "pho_usr_0000000000000000000000alice"

      case id do
        "pho_msg_parent" ->
          json(conn, 200, %{
            "id" => id,
            "space" => %{"id" => space},
            "sentBy" => %{"id" => agent},
            "content" => %{"type" => "text", "text" => "Which plan do you want?"}
          })

        "pho_msg_mine" ->
          json(conn, 200, %{
            "id" => id,
            "space" => %{"id" => space},
            "sentBy" => %{"id" => alice},
            "content" => %{"type" => "text", "text" => "the blue one"}
          })

        "pho_msg_sms" ->
          json(conn, 200, %{
            "id" => id,
            "space" => %{"id" => space},
            "sentBy" => %{"id" => alice},
            "metadata" => %{"transport" => "sms"},
            "content" => %{"type" => "text", "text" => "sent over sms"}
          })

        "pho_msg_elsewhere" ->
          json(conn, 200, %{"id" => id, "space" => %{"id" => "pho_spc_other"}})

        _ ->
          json(conn, 404, %{"code" => "MESSAGE_NOT_FOUND"})
      end
    end

    defp respond(conn, "POST", "/messages") do
      response =
        case setting(:photon_test_send_response, nil) do
          fun when is_function(fun, 2) ->
            fun.(
              Jason.decode!(conn.assigns.request_body),
              get_req_header(conn, "idempotency-key")
            )

          %{with_parent: parent, without_parent: plain} ->
            if Map.has_key?(Jason.decode!(conn.assigns.request_body), "parentMessageId"),
              do: parent,
              else: plain

          # One answer for each request, in order. Later requests are accepted.
          [next | rest] ->
            SystemsRuntime.put_env(:comma_web, :photon_test_send_response, rest)
            next

          [] ->
            nil

          response ->
            response
        end

      case response do
        {status, body} ->
          json(conn, status, body)

        nil ->
          json(conn, 202, %{"id" => "pho_msg_sent", "status" => "dispatched"})
      end
    end

    defp respond(conn, "POST", "/attachments") do
      if is_function(hook = setting(:photon_test_on_upload, nil), 0) do
        SystemsRuntime.delete_env(:comma_web, :photon_test_on_upload)
        hook.()
      end

      [content_type] = get_req_header(conn, "content-type")

      case {setting(:photon_test_upload_status, 201), Plug.Conn.Utils.media_type(content_type)} do
        {201, {:ok, "multipart", "related", %{"boundary" => _} = params}}
        when map_size(params) == 1 ->
          json(conn, 201, %{"id" => "att-out", "contentType" => "image/png"})

        {status, _} when status != 201 ->
          json(conn, status, %{"code" => "UPSTREAM_FAILURE"})

        _ ->
          json(conn, 400, %{"code" => "INVALID_ATTACHMENT_REQUEST"})
      end
    end

    # Received attachments: content type, file name, declared size and bytes.
    @attachments %{
      "att-in" => {"image/png", "../in.png", 16, "test image bytes"},
      "att-gif" => {"image/gif", "party.gif", 16, "GIF89a0123456789"},
      "att-video" => {"video/quicktime", "IMG_0001.MOV", 16, "test video bytes"},
      "att-slow-video" => {"video/quicktime", "slow.mov", 16, "slow video bytes"},
      "att-voice" => {"audio/x-caf", nil, 16, "test voice bytes"},
      "att-pdf" => {"application/pdf", "spec.pdf", 32, "%PDF-1.4"},
      "att-big" => {"video/mp4", "long.mp4", 100 * 1024 * 1024 + 1, nil}
    }

    defp respond(conn, "GET", "/attachments/" <> rest) do
      case String.split(rest, "/") do
        [id] when is_map_key(@attachments, id) ->
          {type, name, size, _bytes} = @attachments[id]

          json(
            conn,
            200,
            %{"contentType" => type, "filename" => name, "sizeBytes" => size}
            |> Map.reject(fn {_key, value} -> is_nil(value) end)
          )

        ["att-slow-video", "content"] ->
          conn = conn |> put_resp_content_type("video/quicktime") |> send_chunked(200)
          {:ok, conn} = chunk(conn, "part-1-")
          SystemsClock.sleep(2_000)

          case chunk(conn, "part-2") do
            {:ok, conn} -> conn
            {:error, _} -> conn
          end

        [id, "content"] when is_map_key(@attachments, id) ->
          {type, _name, _size, bytes} = @attachments[id]
          conn |> put_resp_content_type(type) |> send_resp(200, bytes)

        _ ->
          json(conn, 404, %{"code" => "ATTACHMENT_NOT_FOUND"})
      end
    end

    defp respond(conn, _method, _path), do: json(conn, 404, %{"code" => "NOT_FOUND"})

    defp json(conn, status, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end

    defp setting(key, default), do: SystemsRuntime.get_env(:comma_web, key, default)

    defp notify(message),
      do:
        SystemsRuntime.Proc.send(SystemsRuntime.fetch_env!(:comma_web, :photon_test_pid), message)
  end

  defmodule Workspace do
    def read_upload(_agent_id, path, _title),
      do: {:ok, %{path: path, filename: "result.png", data: "result image bytes"}}

    # The size comes before the bytes. Reading an oversized file is a test failure.
    def read_stream(_agent_id, "/huge.mp4") do
      stream =
        Stream.map([nil], fn _ ->
          SystemsRuntime.Proc.send(
            SystemsRuntime.fetch_env!(:comma_web, :photon_test_pid),
            :huge_file_read
          )

          ""
        end)

      {:ok, stream, 100 * 1024 * 1024 + 1, "huge.mp4"}
    end

    def read_stream(_agent_id, "/clip.mp4"),
      do: {:ok, ["video ", "bytes"], 11, "clip.mp4"}

    def put_ref(agent_id, path, ref) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :photon_test_pid),
        {:published, agent_id, path, ref}
      )

      {:ok, %{path: path, size: ref.size}}
    end
  end

  defmodule Delivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent, payload, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :photon_test_pid),
        {:router_input, agent, payload, opts}
      )

      {:ok, :created}
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    previous =
      for {app, key} <- [
            {:salix_im, :imessage},
            {:salix_im, :imessage_photon},
            {:salix_im, :imessage_photon_guard},
            {:salix_im, :agent_delivery_mod},
            {:salix_im, :agent_workspace_mod},
            {:comma_web, :photon_test_pid},
            {:comma_web, :photon_test_received},
            {:comma_web, :photon_test_sent},
            {:comma_web, :photon_test_space_messages},
            {:comma_web, :photon_test_list_status},
            {:comma_web, :photon_test_list_delay_ms},
            {:comma_web, :photon_test_assignments},
            {:comma_web, :photon_test_mode},
            {:comma_web, :photon_test_resources},
            {:comma_web, :photon_test_send_response},
            {:comma_web, :photon_test_upload_status},
            {:comma_web, :photon_test_on_upload}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    on_exit(fn ->
      PhotonDeliveryGuard.reset(@space)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    base_url = SalixIM.TestSupport.BanditServer.serve_shared_plug!(Photon)

    SystemsRuntime.put_env(:salix_im, :imessage, enabled: false)

    SystemsRuntime.put_env(:salix_im, :imessage_photon,
      enabled: true,
      project_id: @project,
      api_key: "pho_sk_test",
      webhook_secret: @webhook_secret,
      base_url: base_url
    )

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, Delivery)
    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, Workspace)
    SystemsRuntime.put_env(:comma_web, :photon_test_pid, SystemsRuntime.Proc.self())
    PhotonDeliveryGuard.reset(@space)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "photon-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user, %{"name" => "Photon Test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"])
    %{user: user, workspace: workspace, session: session}
  end

  test "phone attempt -> reply from that phone binds -> Router -> bound-space reply -> disconnect",
       %{workspace: workspace, session: session, user: user} do
    %{analytics_worker: analytics} = Comma.AnalyticsTestSupport.setup_collector()
    path = path(workspace)
    assert api(session, :post, path <> "/connect", %{"handle" => "not a phone"}).status == 400

    attempt = api(session, :post, path <> "/connect", %{"handle" => "+1 555-0100"}) |> json(201)
    assert attempt["transport"] == "photon"
    assert attempt["sender_handle"] == @alice
    assert attempt["line_handle"] == @line
    settle_receive({:photon, "POST", "/users", users, _})
    assert Jason.decode!(users) == %{"platform" => "imessage", "handle" => @alice}
    settle_receive({:photon, "POST", "/platforms/imessage/assignments", assign, [_key]})
    assert Jason.decode!(assign) == %{"handle" => @alice}

    state = api(session, :get, path) |> json(200)
    assert state["photon_configured"] and state["pending_claim"]["line_handle"] == @line
    refute Jason.encode!(state) =~ "pho_sk_test"

    # Before confirmation, the phone's messages do not reach the Agent.
    assert :ok = IMessageIntegration.handle_event(event("m1", @alice, "hello?"))
    settle_receive({:photon, "POST", "/messages", hint, _})
    assert Jason.decode!(hint)["content"]["text"] =~ "Connect iMessage"
    settle_refute_receive({:router_input, _, _, _})

    # Another handle cannot use the code, and the attempt stays open.
    assert :ok = IMessageIntegration.handle_event(event("m2", "+15550199", attempt["code"]))
    settle_receive({:photon, "POST", "/messages", _, _})
    refute IMessageLinks.get_link(workspace["id"])

    assert :ok = IMessageIntegration.handle_event(event("m3", @alice, attempt["code"]))
    settle_receive({:photon, "POST", "/messages", confirmation, [_key]})

    assert %{
             "spaceId" => @space,
             "senderId" => @agent_user,
             "content" => %{"type" => "text", "format" => "plain", "text" => text}
           } = Jason.decode!(confirmation)

    assert text ==
             """
             iMessage is connected to Comma.
             Text Comma here like a teammate. Send text or images, and Comma can reply with images, videos and files.\
             """

    # A contact card names the line Comma, with a photo, so the person can save it.
    settle_receive({:photon, "POST", "/attachments", card, _})
    assert card =~ ~s("filename":"Comma.vcf")

    assert card =~
             "BEGIN:VCARD\r\nVERSION:3.0\r\nN:;Comma;;;\r\nFN:Comma\r\nTEL;TYPE=CELL:#{@line}\r\n"

    assert card =~ ~s("contentType":"text/vcard")
    assert card =~ "PHOTO;ENCODING=b;TYPE=PNG:"
    settle_receive({:photon, "POST", "/messages", card_message, _})

    assert %{
             "spaceId" => @space,
             "senderId" => @agent_user,
             "content" => %{"attachmentId" => "att-out"}
           } =
             Jason.decode!(card_message)

    settle_receive({:photon, "POST", "/messages", card_caption, _})

    assert Jason.decode!(card_caption)["content"]["text"] ==
             "Here's my contact card — save it and I'll show up as Comma instead of a number."

    state = api(session, :get, path) |> json(200)
    assert state["connection_active"]
    assert state["link"]["transport"] == "photon"
    assert state["link"]["sender_handle"] == @alice
    refute state["pending_claim"]

    assert :ok = IMessageIntegration.handle_event(event("m4", @alice, "hello Comma"))
    settle_receive({:router_input, router, payload, opts})
    assert router == workspace["router_agent_id"]
    assert inspect(payload) =~ "hello Comma"
    assert opts[:source_message_id] =~ "m4"
    assert payload.trusted_origin["provider_context"]["chat_id"] == @space

    # The start, binding and bound person's message are observed; the unbound
    # sender's messages and the connection code text are not.
    events = Comma.AnalyticsTestSupport.collect(analytics)

    assert [started] =
             Enum.filter(events, &(&1["event"] == "comma_integration_connect_started"))

    assert started["distinct_id"] == user["id"]
    assert started["properties"]["integration"] == "imessage"
    assert started["properties"]["workspace_id"] == workspace["id"]
    assert started["properties"]["initiator_kind"] == "human"

    assert [connected] = Enum.filter(events, &(&1["event"] == "comma_integration_connected"))
    assert connected["distinct_id"] == user["id"]
    assert connected["properties"]["integration"] == "imessage"
    assert connected["properties"]["workspace_id"] == workspace["id"]

    assert [received] = Enum.filter(events, &(&1["event"] == "comma_channel_message_received"))
    assert received["distinct_id"] == user["id"]
    assert received["properties"]["integration"] == "imessage"
    assert received["properties"]["workspace_id"] == workspace["id"]
    refute Jason.encode!(events) =~ "hello Comma"
    refute Jason.encode!(events) =~ @alice
    refute Jason.encode!(events) =~ attempt["code"]

    connect_id = state["link"]["connection_id"]

    assert [
             %{
               "provider" => "imessage",
               "tool" => "im_api.imessage.send_message",
               "connect_id" => ^connect_id,
               "chat_id" => @space,
               "ready" => true
             }
           ] = CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    assert CommaWeb.ProactiveDelivery.personal_targets(workspace, "other-user") == []

    photon_cfg = SystemsRuntime.get_env(:salix_im, :imessage_photon)
    SystemsRuntime.put_env(:salix_im, :imessage_photon, Keyword.put(photon_cfg, :enabled, false))
    assert CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"]) == []
    SystemsRuntime.put_env(:salix_im, :imessage_photon, photon_cfg)

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             SalixIM.Provider.call_api(router, "imessage", "imessage.send_message", %{
               "connect_id" => connect_id,
               "params" => %{"chat_id" => @space, "text" => "Hello Alice"}
             })

    settle_receive({:photon, "POST", "/messages", reply, _})
    assert %{"spaceId" => @space, "senderId" => @agent_user} = Jason.decode!(reply)

    assert {:error, _} =
             SalixIM.Provider.call_api(router, "imessage", "imessage.send_message", %{
               "connect_id" => connect_id,
               "params" => %{"chat_id" => "pho_spc_someone_else", "text" => "private"}
             })

    settle_refute_receive({:photon, "POST", "/messages", _, _})

    api(session, :delete, path, %{}) |> json(200)
    settle_receive({:photon, "DELETE", "/platforms/imessage/assignments/asg-1", _, _})
    assert CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"]) == []
    refute IMessageLinks.get_link(workspace["id"])

    # A second disconnect removes nothing and adds no second analytics event.
    api(session, :delete, path, %{}) |> json(200)

    disconnected_events =
      analytics
      |> Comma.AnalyticsTestSupport.collect()
      |> Enum.filter(&(&1["event"] == "comma_integration_disconnected"))

    assert [disconnected] = disconnected_events
    assert disconnected["distinct_id"] == user["id"]
    assert disconnected["properties"]["integration"] == "imessage"
    assert disconnected["properties"]["workspace_id"] == workspace["id"]

    assert {:error, _} =
             SalixIM.Provider.call_api(router, "imessage", "imessage.send_message", %{
               "connect_id" => connect_id,
               "params" => %{"chat_id" => @space, "text" => "late reply"}
             })

    settle_refute_receive({:photon, "POST", "/messages", _, _})
  end

  test "connect reuses a shared line already assigned to this account", %{
    workspace: workspace,
    session: session
  } do
    SystemsRuntime.put_env(:comma_web, :photon_test_assignments, [
      %{"assignmentId" => "asg-existing", "assignedPhoneNumber" => @line, "handle" => @alice}
    ])

    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"handle" => @alice}) |> json(201)

    assert attempt["line_handle"] == @line
    assert attempt["sender_handle"] == @alice
  end

  test "a dedicated project binds on its own line, with no assignment", %{
    workspace: workspace,
    session: session
  } do
    SystemsRuntime.put_env(:comma_web, :photon_test_mode, "dedicated")

    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [
      %{"resourceId" => "pho_res_1", "detail" => %{"phoneNumber" => @line}}
    ])

    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"handle" => @alice}) |> json(201)

    assert attempt["line_handle"] == @line
    assert_received {:photon_resources, %{"ability" => "imessage", "state" => "active"}}
    refute_received {:photon, "POST", "/users", _, _}
    refute_received {:photon, "POST", "/platforms/imessage/assignments", _, _}

    assert :ok = IMessageIntegration.handle_event(event("m-code", @alice, attempt["code"]))

    assert %{transport: "photon", sender_handle: @alice, assignment_id: nil} =
             IMessageLinks.get_link(workspace["id"])

    assert api(session, :delete, path(workspace)) |> json(200) == %{"disconnected" => true}
    refute_received {:photon, "DELETE", "/platforms/imessage/assignments/" <> _, _, _}
  end

  test "a dedicated project attempt with no handle binds whoever sends the code", %{
    workspace: workspace,
    session: session
  } do
    SystemsRuntime.put_env(:comma_web, :photon_test_mode, "dedicated")

    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [
      %{"resourceId" => "pho_res_1", "detail" => %{"phoneNumber" => @line}}
    ])

    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"transport" => "photon"})
      |> json(201)

    assert attempt["line_handle"] == @line
    assert attempt["sender_handle"] == nil
    assert api(session, :get, path(workspace)) |> json(200) |> get_in(["pending_claim", "code"])
    refute MapSet.member?(IMessageLinks.photon_handles_in_use(), nil)

    assert :ok = IMessageIntegration.handle_event(event("d1", @alice, "hello?"))
    assert [hint] = drain_sends()
    assert Jason.decode!(hint)["content"]["text"] =~ "Connect iMessage"
    refute IMessageLinks.get_link(workspace["id"])

    assert :ok = IMessageIntegration.handle_event(event("d2", @alice, attempt["code"]))

    assert %{transport: "photon", sender_handle: @alice, assignment_id: nil} =
             IMessageLinks.get_link(workspace["id"])

    # The attempt is spent: nobody else can take the binding with the same code.
    assert :ok = IMessageIntegration.handle_event(event("d3", "+15550199", attempt["code"]))
    assert %{sender_handle: @alice} = IMessageLinks.get_link(workspace["id"])
  end

  test "a taken attempt stays pending while its binding is made", %{
    workspace: workspace,
    session: session
  } do
    SystemsRuntime.put_env(:comma_web, :photon_test_mode, "dedicated")

    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [
      %{"resourceId" => "pho_res_1", "detail" => %{"phoneNumber" => @line}}
    ])

    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"transport" => "photon"})
      |> json(201)

    assert {:ok, _taken} = IMessageLinks.take_claim(attempt["code"], "photon", @alice)

    state = api(session, :get, path(workspace)) |> json(200)
    assert state["pending_claim"]["code"] == attempt["code"]
    assert state["link"] == nil

    # The code is spent: it binds nobody while it is shown.
    refute IMessageLinks.photon_claim_code?(@alice, attempt["code"])

    # A binding that never completes ends the wait.
    Comma.Repo.update_all(Comma.Data.IMessageDMClaimCode,
      set: [consumed_at: DateTime.add(SystemsClock.utc_now(), -61, :second)]
    )

    refute api(session, :get, path(workspace)) |> json(200) |> Map.get("pending_claim")
  end

  test "a shared project needs a handle", %{workspace: workspace, session: session} do
    conn = api(session, :post, path(workspace) <> "/connect", %{"transport" => "photon"})

    assert conn.status == 409
    assert Jason.decode!(conn.resp_body)["error"] =~ "imessage_handle_required"
    refute IMessageLinks.get_active_claim(workspace["id"])
    refute_received {:photon, "POST", "/platforms/imessage/assignments", _, _}
  end

  test "a sender with no binding gets one guidance reply a day" do
    stranger = "+15550199"

    assert :ok = IMessageIntegration.handle_event(event("g1", stranger, "hello"))
    assert [guidance] = drain_sends()
    assert Jason.decode!(guidance)["content"]["text"] =~ "Connect iMessage"

    assert :ok = IMessageIntegration.handle_event(event("g2", stranger, "hello again"))
    assert :ok = IMessageIntegration.handle_event(event("g3", stranger, "bridgebot status"))
    assert :ok = IMessageIntegration.handle_event(event("g4", stranger, "bridgebot connect nope"))
    assert [] = drain_sends()

    assert :ok = IMessageIntegration.handle_event(event("g5", "+15550198", "hello"))
    assert [_] = drain_sends()

    Comma.Repo.query!(
      "UPDATE comma_imessage_guidance_replies SET replied_at = replied_at - interval '25 hours' WHERE sender_handle = $1",
      [stranger]
    )

    assert :ok = IMessageIntegration.handle_event(event("g6", stranger, "hello later"))
    assert [_] = drain_sends()
  end

  test "after a connect, the Agent gets the latest Messages sent with no binding, once", %{
    workspace: workspace,
    session: session
  } do
    now = SystemsClock.utc_now()
    at = fn seconds -> now |> DateTime.add(seconds, :second) |> DateTime.to_iso8601() end

    text = fn id, handle, body, seconds ->
      received(id, handle, %{"type" => "text", "format" => "plain", "text" => body}, at.(seconds))
    end

    assert :ok = IMessageIntegration.handle_event(event("u1", @alice, "hello?"))
    assert [_guidance] = drain_sends()
    assert :ok = IMessageIntegration.handle_event(event("u2", @alice, "bridgebot status"))

    unbound = for n <- 1..6, do: text.("u-#{n}", @alice, "question #{n}", n * 60)

    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"handle" => @alice}) |> json(201)

    flush_requests()
    code = text.("u-code", @alice, attempt["code"], 600)

    # Photon lists a Space newest first.
    SystemsRuntime.put_env(
      :comma_web,
      :photon_test_received,
      [
        text.("u-after", @alice, "sent after the code", 660),
        code,
        text.("u-other", "+15550199", "someone else", 590),
        text.("u-command", @alice, "bridgebot status", 580)
        | Enum.reverse(unbound)
      ] ++ [text.("u-old", @alice, "before the guidance", -3_600)]
    )

    {:ok, code_event} = PhotonIMessage.to_event(code)
    assert :ok = IMessageIntegration.handle_event(code_event)

    assert_received {:photon_list,
                     %{"spaceId" => @space, "perspectiveUserId" => @agent_user} = query}

    refute Map.has_key?(query, "createdSince")
    assert [welcome, _contact_card, _caption] = drain_sends()
    assert Jason.decode!(welcome)["content"]["text"] =~ "iMessage is connected"

    settle_receive({:router_input, router, payload, opts})
    assert router == workspace["router_agent_id"]
    input = inspect(payload)

    for n <- 2..6, do: assert(input =~ "question #{n}")

    for hidden <- ["question 1", "bridgebot", "someone else", "after the code", "before the"],
        do: refute(input =~ hidden)

    assert opts[:source_message_id] =~ "burst:"
    settle_refute_receive({:router_input, _, _, _})

    # A sender that already had a binding gets nothing replayed on a new connect.
    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"handle" => @alice}) |> json(201)

    flush_requests()
    code = text.("u-code-2", @alice, attempt["code"], 700)
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [code | Enum.reverse(unbound)])
    {:ok, code_event} = PhotonIMessage.to_event(code)
    assert :ok = IMessageIntegration.handle_event(code_event)
    assert [_welcome, _contact_card, _caption] = drain_sends()
    refute_received {:photon_list, %{"spaceId" => _}}
    settle_refute_receive({:router_input, _, _, _})
  end

  # Updated: group replies are now supported behind `group_replies: true`,
  # while disabled (default) or unaddressed plain group messages remain ignored
  # without replies or consuming the unbound sender's daily guidance quota.
  test "group spaces with two participantIds are ignored without replies or quota use", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    stranger = "+15550177"
    group_space = "pho_spc_0000000000000000000000group"

    for {id, handle} <- [{"grp-bound", @alice}, {"grp-unbound", stranger}] do
      msg =
        received(id, handle, %{"type" => "text", "format" => "plain", "text" => "hi group"}, nil)
        |> put_in(["space", "id"], group_space)
        |> put_in(["space", "kind"], "group")

      assert {:ok,
              %{
                "message" => %{
                  "is_group" => true,
                  "bot_mentioned" => false,
                  "mentions" => [],
                  "agent_user_id" => @agent_user
                }
              } = group_event} =
               PhotonIMessage.to_event(msg)

      assert :ok = IMessageIntegration.handle_event(group_event)
    end

    assert [] = drain_sends()
    settle_refute_receive({:router_input, ^agent, _, _})

    # Ignoring the group message must not consume the unbound sender's daily guidance quota.
    assert :ok = IMessageIntegration.handle_event(event("dm-after-grp", stranger, "hello"))
    assert [guidance] = drain_sends()
    assert Jason.decode!(guidance)["content"]["text"] =~ "Connect iMessage"

    # Unrecognized non-direct kinds also fail closed as group; missing kind falls back to count.
    unknown_kind =
      received(
        "grp-unknown",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "hi"},
        nil
      )
      |> put_in(["space", "kind"], "channel")

    assert {:ok, %{"message" => %{"is_group" => true}}} = PhotonIMessage.to_event(unknown_kind)

    missing_kind =
      received("dm-nokind", @alice, %{"type" => "text", "format" => "plain", "text" => "hi"}, nil)
      |> update_in(["space"], &Map.delete(&1, "kind"))

    assert {:ok, %{"message" => %{"is_group" => false}}} = PhotonIMessage.to_event(missing_kind)
  end

  test "XML mention parsing extracts mentions, strips formatting, and blocks plain or escaped forgery" do
    group_space = "pho_spc_0000000000000000000000group"

    xml_msg =
      received(
        "xml-1",
        @alice,
        %{
          "type" => "text",
          "format" => "xml",
          "text" =>
            ~s(<b>Hey</b> <mention user="#{@agent_user}" handle="+1 555-999-0000">Comma</mention> &amp; <mention user="pho_usr_other">@Bob</mention> <effect type="slam">now</effect> <emoji id="1" /> &lt;ok&gt;)
        },
        nil
      )
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    assert {:ok, %{"message" => parsed}} = PhotonIMessage.to_event(xml_msg)
    assert parsed["bot_mentioned"] == true
    assert parsed["text"] == "Hey @Comma & @Bob now  <ok>"

    assert parsed["mentions"] == [
             %{"user" => @agent_user, "handle" => "+15559990000", "display" => "Comma"},
             %{"user" => "pho_usr_other", "display" => "@Bob"}
           ]

    # Plain format can never forge a mention.
    plain_forged =
      received(
        "plain-forge",
        @alice,
        %{
          "type" => "text",
          "format" => "plain",
          "text" => ~s(<mention user="#{@agent_user}">Comma</mention> hi)
        },
        nil
      )
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    assert {:ok, %{"message" => forged_plain}} = PhotonIMessage.to_event(plain_forged)
    assert forged_plain["bot_mentioned"] == false
    assert forged_plain["mentions"] == []

    # Escaped XML tags remain literal text and never become mentions.
    escaped_forged =
      received(
        "xml-forge",
        @alice,
        %{
          "type" => "text",
          "format" => "xml",
          "text" => ~s(&lt;mention user="#{@agent_user}"&gt;Comma&lt;/mention&gt; hi)
        },
        nil
      )
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    assert {:ok, %{"message" => forged_xml}} = PhotonIMessage.to_event(escaped_forged)
    assert forged_xml["bot_mentioned"] == false
    assert forged_xml["mentions"] == []
    assert forged_xml["text"] == ~s(<mention user="#{@agent_user}">Comma</mention> hi)

    # Multi-part group content merges text, flattens attachments and mentions.
    multipart =
      received(
        "multi-1",
        @alice,
        %{
          "type" => "group",
          "parts" => [
            %{"type" => "attachment", "attachmentId" => "att-in"},
            %{
              "type" => "text",
              "format" => "xml",
              "text" => ~s(<mention user="#{@agent_user}">Comma</mention> what is this?)
            }
          ]
        },
        nil
      )
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    assert {:ok, %{"message" => multi_msg}} = PhotonIMessage.to_event(multipart)
    assert multi_msg["bot_mentioned"] == true
    assert multi_msg["text"] == "@Comma what is this?"
    assert multi_msg["attachments"] == [%{"attachment_id" => "att-in"}]
    assert length(multi_msg["mentions"]) == 1

    # Group space without receivedBy never falls back to participants for agent_user_id.
    no_receiver =
      xml_msg
      |> Map.delete("receivedBy")
      |> put_in(["space", "participantIds"], [@alice_user, @agent_user, "pho_usr_other"])

    assert {:ok, %{"message" => no_recv_msg}} = PhotonIMessage.to_event(no_receiver)
    assert no_recv_msg["agent_user_id"] == nil
    assert no_recv_msg["bot_mentioned"] == false

    # Adversarial 16 KB unclosed `<a<a...` XML payload stays linear-time and emits no mentions.
    adversarial_xml =
      received(
        "xml-dos",
        @alice,
        %{"type" => "text", "format" => "xml", "text" => String.duplicate("<a", 8_192)},
        nil
      )
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    assert {:ok, %{"message" => dos_msg}} = PhotonIMessage.to_event(adversarial_xml)
    assert dos_msg["mentions"] == []
    assert dos_msg["bot_mentioned"] == false
    assert byte_size(dos_msg["text"]) == 16_384
  end

  test "group burst merges same-sender image + @mention, isolates senders, and skips unbound or chatter",
       %{workspace: workspace, user: user} do
    _agent = bind(workspace, user)
    group_space = "pho_spc_0000000000000000000000group"
    now = SystemsClock.utc_now()
    t0 = DateTime.to_iso8601(now)
    t1 = DateTime.to_iso8601(DateTime.add(now, 1, :second))

    img_msg =
      received("grp-img", @alice, %{"type" => "attachment", "attachmentId" => "att-in"}, t0)
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    mention_msg =
      received(
        "grp-mention",
        @alice,
        %{
          "type" => "text",
          "format" => "xml",
          "text" => ~s(<mention user="#{@agent_user}">Comma</mention> describe this)
        },
        t1
      )
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    {:ok, ev_img} = PhotonIMessage.to_event(img_msg)
    {:ok, ev_mention} = PhotonIMessage.to_event(mention_msg)

    merged =
      IMessagePhotonRuntime.merge([
        {"grp-img", now, ev_img},
        {"grp-mention", DateTime.add(now, 1, :second), ev_mention}
      ])

    assert merged["message"]["message_id"] == "grp-mention"
    assert merged["message"]["bot_mentioned"] == true
    assert merged["message"]["text"] == "@Comma describe this"
    assert merged["message"]["attachments"] == [%{"attachment_id" => "att-in"}]
    assert merged["message"]["source_message_ids"] == ["grp-img", "grp-mention"]

    # With group_replies disabled (default), bound sender's group image + mention
    # skips the burst hold window and completes immediately.
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [img_msg, mention_msg])
    assert :ok = IMessagePhotonRuntime.run_once()

    # With group_replies enabled, bound sender's image + mention enters the hold window.
    photon_cfg = SystemsRuntime.get_env(:salix_im, :imessage_photon)

    SystemsRuntime.put_env(
      :salix_im,
      :imessage_photon,
      Keyword.put(photon_cfg, :group_replies, true)
    )

    img_msg2 = %{img_msg | "id" => "grp-img-2"}
    mention_msg2 = %{mention_msg | "id" => "grp-mention-2"}
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [img_msg2, mention_msg2])
    assert {:hold, _ms} = IMessagePhotonRuntime.run_once()

    # Reply-to-Comma messages in a group also enter the hold window so a preceding image merges.
    reply_msg =
      received(
        "grp-reply-1",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "follow-up question"},
        t1
      )
      |> Map.put("parentMessageId", "pho_msg_comma_prev")
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [reply_msg])
    assert {:hold, _ms} = IMessagePhotonRuntime.run_once()

    # Replies targeting different parents within 2 s split into separate bursts instead of merging.
    reply_other =
      received(
        "grp-reply-other",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "replying to friend"},
        t0
      )
      |> Map.put("parentMessageId", "pho_msg_friend_1")
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    reply_comma =
      received(
        "grp-reply-comma",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "replying to comma"},
        t1
      )
      |> Map.put("parentMessageId", "pho_msg_comma_prev")
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    # Pass 1 splits reply_other into ready (checkpointed) while holding reply_comma alone.
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [reply_other, reply_comma])
    assert {:hold, _ms} = IMessagePhotonRuntime.run_once()
    settle_receive({:photon, "GET", "/messages/pho_msg_friend_1", _, _})
    refute_received {:photon, "GET", "/messages/pho_msg_comma_prev", _, _}

    # Advancing past quiet window flushes reply_comma as its own single-message event.
    SystemsClock.advance(2_500)
    assert :ok = IMessagePhotonRuntime.run_once()
    settle_receive({:photon, "GET", "/messages/pho_msg_comma_prev", _, _})
    settle()

    # Plain group chatter and unbound senders do not enter the hold window.
    chatter =
      received("grp-chat", @alice, %{"type" => "text", "format" => "plain", "text" => "lol"}, t0)
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    unbound_mention =
      received(
        "grp-stranger",
        "+15550199",
        %{
          "type" => "text",
          "format" => "xml",
          "text" => ~s(<mention user="#{@agent_user}">Comma</mention> hi)
        },
        t1
      )
      |> put_in(["space", "id"], group_space)
      |> put_in(["space", "kind"], "group")

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [chatter, unbound_mention])
    assert :ok = IMessagePhotonRuntime.run_once()
  end

  test "list_space_messages omits direction and send_text_idempotent treats IDEMPOTENCY_KEY_REUSED as sent" do
    group_space = "pho_spc_0000000000000000000000group"

    sample =
      received("m-hist-1", @alice, %{"type" => "text", "format" => "plain", "text" => "hi"}, nil)

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [sample])

    assert {:ok, [^sample]} = PhotonIMessage.list_space_messages(group_space, @agent_user, 25)

    assert_received {:photon_list, params}
    assert params["spaceId"] == group_space
    assert params["perspectiveUserId"] == @agent_user
    assert params["order"] == "desc"
    assert params["pageSize"] == "25"
    assert params["includeDeleted"] == "false"
    refute Map.has_key?(params, "direction")

    key = "comma-send-deterministic-key-1234567890"

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             PhotonIMessage.send_text_idempotent(@agent_user, group_space, "hello", "m-1", key)

    assert_received {:photon, "POST", "/messages", body, [^key]}
    decoded = Jason.decode!(body)
    assert decoded["spaceId"] == group_space
    assert decoded["parentMessageId"] == "m-1"
    assert decoded["content"]["text"] == "hello"

    SystemsRuntime.put_env(
      :comma_web,
      :photon_test_send_response,
      {422, %{"code" => "IDEMPOTENCY_KEY_REUSED", "detail" => "already used"}}
    )

    assert {:ok, %{"already_sent" => true, "idempotency_key" => ^key}} =
             PhotonIMessage.send_text_idempotent(@agent_user, group_space, "hello", "m-1", key)

    # 409 SPACE_NOT_SENDABLE reply fallback derives a deterministic "-plain" idempotency key.
    flush_requests()
    long_key = "comma-send-" <> String.duplicate("a", 43)
    expected_fallback_key = binary_part(long_key, 0, min(byte_size(long_key), 58)) <> "-plain"
    assert byte_size(expected_fallback_key) <= 64

    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent:
        {409,
         %{
           "code" => "SPACE_NOT_SENDABLE",
           "detail" => "Replies are not supported for this Space"
         }},
      without_parent: {202, %{"id" => "pho_msg_plain_fallback", "status" => "dispatched"}}
    })

    assert {:ok,
            %{"message_id" => "pho_msg_plain_fallback", "reply_fallback" => "ordinary_message"}} =
             PhotonIMessage.send_text_idempotent(
               @agent_user,
               group_space,
               "hello fallback",
               "m-2",
               long_key
             )

    assert_received {:photon, "POST", "/messages", _, [^long_key]}
    assert_received {:photon, "POST", "/messages", fallback_body, [^expected_fallback_key]}
    refute Map.has_key?(Jason.decode!(fallback_body), "parentMessageId")

    # Replay when fallback already succeeded (IDEMPOTENCY_KEY_REUSED on fallback) is treated as sent.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent:
        {409,
         %{
           "code" => "SPACE_NOT_SENDABLE",
           "detail" => "Replies are not supported for this Space"
         }},
      without_parent: {422, %{"code" => "IDEMPOTENCY_KEY_REUSED", "detail" => "already used"}}
    })

    assert {:ok, %{"already_sent" => true, "idempotency_key" => ^long_key}} =
             PhotonIMessage.send_text_idempotent(
               @agent_user,
               group_space,
               "hello fallback",
               "m-2",
               long_key
             )

    # 422 MESSAGE_TYPE_UNSUPPORTED on a reply also falls back once to plain send under "-plain".
    flush_requests()

    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent:
        {422,
         %{
           "code" => "MESSAGE_TYPE_UNSUPPORTED",
           "detail" =>
             "The message you're replying to isn't an iMessage, so we can't reply to it."
         }},
      without_parent: {202, %{"id" => "pho_msg_sms_plain", "status" => "dispatched"}}
    })

    assert {:ok, %{"message_id" => "pho_msg_sms_plain", "reply_fallback" => "ordinary_message"}} =
             PhotonIMessage.send_text_idempotent(
               @agent_user,
               group_space,
               "hello sms fallback",
               "m-3",
               long_key
             )

    assert_received {:photon, "POST", "/messages", _, [^long_key]}
    assert_received {:photon, "POST", "/messages", sms_fallback_body, [^expected_fallback_key]}
    refute Map.has_key?(Jason.decode!(sms_fallback_body), "parentMessageId")
  end

  test "NUL characters in a pasted code do not stop the receiver", %{
    workspace: workspace,
    user: user
  } do
    {:ok, attempt} =
      IMessageIntegration.start_connect(user, %{}, workspace["id"], %{"handle" => @alice})

    pasted = attempt["code"] <> String.duplicate(<<0>>, 12)

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [
      received(
        "m-nul",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => pasted},
        DateTime.to_iso8601(SystemsClock.utc_now())
      )
    ])

    assert :ok = IMessagePhotonRuntime.run_once()
    assert %{sender_handle: @alice} = IMessageLinks.get_link(workspace["id"])
  end

  test "a code sent from another account says so, every time", %{
    workspace: workspace,
    user: user
  } do
    {:ok, attempt} =
      IMessageIntegration.start_connect(user, %{}, workspace["id"], %{"handle" => "+15550111"})

    flush_requests()

    for {id, text} <- [
          {"w1", attempt["code"]},
          {"w2", attempt["code"]},
          {"w3", "bridgebot connect " <> attempt["code"]}
        ] do
      assert :ok = IMessageIntegration.handle_event(event(id, @alice, text))
      assert [reply] = drain_sends()
      assert Jason.decode!(reply)["content"]["text"] =~ "different iMessage account"
    end

    assert is_nil(IMessageLinks.get_link(workspace["id"]))
  end

  test "a binding that fails after its code is taken says so every time and logs why", %{
    workspace: workspace,
    user: user
  } do
    Comma.Repo.query!("UPDATE comma_workspaces SET salix_group_id = $1 WHERE id = $2", [
      "grp1_0_0",
      workspace["id"]
    ])

    for id <- ["f1", "f2"] do
      {:ok, attempt} =
        IMessageIntegration.start_connect(user, %{}, workspace["id"], %{"handle" => @alice})

      flush_requests()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok =
                   IMessageIntegration.handle_event(
                     event(id, @alice, "bridgebot connect " <> attempt["code"])
                   )
        end)

      assert log =~ "imessage_connect_failed transport=photon stage=link reason="
      refute log =~ @alice
      assert [reply] = drain_sends()
      assert Jason.decode!(reply)["content"]["text"] =~ "Could not connect iMessage"
    end

    assert is_nil(IMessageLinks.get_link(workspace["id"]))
  end

  test "a handle takes its country code after + or 00, with common separators" do
    for typed <- ["+1 (555) 010-0", "001 555 0100", "\uFF0B1\u00A0555\u2011010.0"],
        do: assert(PhotonIMessage.normalize_handle(typed) == @alice)

    for typed <- ["5550100", "0 555 0100", "+0 555 0100"],
        do: assert(is_nil(PhotonIMessage.normalize_handle(typed)))
  end

  test "disconnecting gives the sender a new guidance reply", %{
    workspace: workspace,
    user: user,
    session: session
  } do
    assert :ok = IMessageIntegration.handle_event(event("r1", @alice, "hello"))
    assert [_guidance] = drain_sends()

    bind(workspace, user)
    assert api(session, :delete, path(workspace)) |> json(200) == %{"disconnected" => true}
    flush_requests()

    assert :ok = IMessageIntegration.handle_event(event("r2", @alice, "still there?"))
    assert [guidance] = drain_sends()
    assert Jason.decode!(guidance)["content"]["text"] =~ "Connect iMessage"
  end

  test "a dedicated project with no active line reports no capacity" do
    SystemsRuntime.put_env(:comma_web, :photon_test_mode, "dedicated")
    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [])

    assert {:error, :imessage_capacity_reached} = PhotonIMessage.line_for(@alice)
  end

  test "webhook needs a fresh Photon signature over the raw body" do
    body = ~s({ "type": "message.received", "data": {} })
    now = DateTime.to_unix(SystemsClock.utc_now())

    assert webhook(body, now, sign(body, now)).status == 200

    assert webhook(body, now, sign(body, now, "whsec_" <> Base.encode64("other secret"))).status ==
             401

    assert webhook(body <> " ", now, sign(body, now)).status == 401
    assert webhook(body, now - 301, sign(body, now - 301)).status == 401
    assert webhook(body, now, "").status == 401
    assert webhook(body, now + 301, sign(body, now + 301)).status == 401
    assert webhook(body, now, sign(body, now), "other-id").status == 401
    assert webhook(body, now, sign(body, now), "").status == 401
    assert webhook(body, now, "v1,invalid " <> sign(body, now)).status == 200

    SystemsRuntime.put_env(:salix_im, :imessage_photon, enabled: false)
    assert webhook(body, now, sign(body, now)).status == 503
  end

  test "message.failed webhook logs RFC 9457 content failures at warning and auxiliary failures at info" do
    now = DateTime.to_unix(SystemsClock.utc_now())

    timeout_failed =
      Jason.encode!(%{
        "type" => "message.failed",
        "data" => %{
          "object" => %{
            "id" => "pho_msg_failed_timeout",
            "platform" => "imessage",
            "status" => "failed",
            "space" => %{"id" => @space},
            "content" => %{
              "type" => "attachment",
              "text" => "private user text must not be logged"
            },
            "metadata" => %{"transport" => "imessage"},
            "failure" => %{
              "code" => "MESSAGE_SUBMISSION_UNKNOWN",
              "status" => 504,
              "title" => "Message Submission Unknown",
              "detail" => "We couldn't confirm whether this operation took effect on iMessage."
            }
          }
        }
      })

    assert {:failed,
            %{
              message_id: "pho_msg_failed_timeout",
              space_id: @space,
              content_type: "attachment",
              failure_code: "MESSAGE_SUBMISSION_UNKNOWN",
              failure_status: 504,
              failure_title: "Message Submission Unknown",
              failure_detail:
                "We couldn't confirm whether this operation took effect on iMessage.",
              failure_message:
                "We couldn't confirm whether this operation took effect on iMessage.",
              message_transport: "imessage"
            }} = PhotonIMessage.webhook_event(timeout_failed)

    unsupported_failed =
      Jason.encode!(%{
        "type" => "message.failed",
        "data" => %{
          "object" => %{
            "id" => "pho_msg_failed_sms",
            "platform" => "imessage",
            "status" => "failed",
            "space" => %{"id" => @space},
            "content" => %{"type" => "text", "text" => "private user text must not be logged"},
            "metadata" => %{"transport" => "sms"},
            "failure" => %{
              "code" => "MESSAGE_TYPE_UNSUPPORTED",
              "status" => 422,
              "title" => "Message Type Unsupported"
            }
          }
        }
      })

    assert {:failed,
            %{
              message_id: "pho_msg_failed_sms",
              failure_code: "MESSAGE_TYPE_UNSUPPORTED",
              failure_status: 422,
              failure_title: "Message Type Unsupported",
              failure_detail: nil,
              failure_message: "Message Type Unsupported",
              message_transport: "sms"
            }} = PhotonIMessage.webhook_event(unsupported_failed)

    for payload <- [timeout_failed, unsupported_failed] do
      warn_log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          assert webhook(payload, now, sign(payload, now)).status == 200
        end)

      assert warn_log =~ "imessage_photon_message_failed"
      refute warn_log =~ "private user text must not be logged"
      settle_refute_receive({:photon_list, _})
    end

    for aux_type <- ["space.typing.update", "typing", "profile"] do
      aux_failed =
        Jason.encode!(%{
          "type" => "message.failed",
          "data" => %{
            "object" => %{
              "id" => "pho_msg_failed_#{aux_type}",
              "platform" => "imessage",
              "status" => "failed",
              "space" => %{"id" => @space},
              "content" => %{"type" => aux_type},
              "failure" => %{
                "code" => "MESSAGE_TYPE_UNSUPPORTED",
                "status" => 422,
                "title" => "Message Type Unsupported"
              }
            }
          }
        })

      aux_warn_log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          assert webhook(aux_failed, now, sign(aux_failed, now)).status == 200
        end)

      refute aux_warn_log =~ "imessage_photon_message_failed"
    end
  end

  test "send_text logs imessage_photon_message_accepted with opaque metadata and no body text" do
    test_pid = SystemsRuntime.Proc.self()
    handler_id = :"photon_accept_obs_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :logger.add_handler(handler_id, __MODULE__.LogCollector, %{
        parent: test_pid
      })

    on_exit(fn -> :logger.remove_handler(handler_id) end)

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             PhotonIMessage.send_text(@bot, @space, "secret body text")

    assert_received {:log_event, :info, "imessage_photon_message_accepted", meta}
    assert meta[:message_id] == "pho_msg_sent"
    assert meta[:space_id] == @space
    assert meta[:content_type] == "text"
    assert meta[:message_status] == "dispatched"
    refute inspect(meta) =~ "secret body text"
  end

  test "ignored Photon webhooks log safe metadata at info and unmatched message.failed at warning" do
    now = DateTime.to_unix(SystemsClock.utc_now())
    test_pid = SystemsRuntime.Proc.self()
    handler_id = :"photon_ignore_obs_\#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :logger.add_handler(handler_id, __MODULE__.LogCollector, %{
        parent: test_pid
      })

    on_exit(fn -> :logger.remove_handler(handler_id) end)

    updated =
      Jason.encode!(%{
        "type" => "message.updated",
        "data" => %{
          "object" => %{
            "id" => "pho_msg_updated_1",
            "platform" => "imessage",
            "status" => "delivered",
            "space" => %{"id" => @space},
            "content" => %{"type" => "text", "text" => "private updated text"},
            "metadata" => %{"transport" => "imessage"}
          }
        }
      })

    assert :ignore = PhotonIMessage.webhook_event(updated)
    assert webhook(updated, now, sign(updated, now)).status == 200

    assert_received {:log_event, :info, "imessage_photon_webhook_ignored", updated_meta}
    assert updated_meta[:event_type] == "message.updated"
    assert updated_meta[:platform] == "imessage"
    assert updated_meta[:message_id] == "pho_msg_updated_1"
    assert updated_meta[:space_id] == @space
    assert updated_meta[:content_type] == "text"
    assert updated_meta[:message_status] == "delivered"
    assert updated_meta[:message_transport] == "imessage"
    refute inspect(updated_meta) =~ "private updated text"
    settle_refute_receive({:photon_list, _})

    sms_failed =
      Jason.encode!(%{
        "type" => "message.failed",
        "data" => %{
          "object" => %{
            "id" => "pho_msg_failed_unmatched",
            "platform" => "sms",
            "status" => "failed",
            "space" => "non-map-space",
            "content" => "non-map-content"
          }
        }
      })

    assert :ignore = PhotonIMessage.webhook_event(sms_failed)
    assert webhook(sms_failed, now, sign(sms_failed, now)).status == 200

    assert_received {:log_event, :warning, "imessage_photon_webhook_ignored", failed_meta}
    assert failed_meta[:event_type] == "message.failed"
    assert failed_meta[:platform] == "sms"
    assert failed_meta[:message_id] == "pho_msg_failed_unmatched"
    assert is_nil(failed_meta[:space_id])
    assert is_nil(failed_meta[:content_type])
  end

  test "to_event and burst merge carry Photon metadata.transport" do
    at = DateTime.to_iso8601(SystemsClock.utc_now())

    msg1 =
      received("m-sms-1", @alice, %{"type" => "text", "format" => "plain", "text" => "hi"}, at)
      |> Map.put("metadata", %{"transport" => "SMS"})

    msg2 =
      received("m-sms-2", @alice, %{"type" => "text", "format" => "plain", "text" => "there"}, at)
      |> Map.put("metadata", %{"transport" => "sms"})

    assert {:ok, ev1} = PhotonIMessage.to_event(msg1)
    assert {:ok, ev2} = PhotonIMessage.to_event(msg2)
    assert ev1["message"]["message_transport"] == "sms"

    merged = IMessagePhotonRuntime.merge([{"m-sms-1", at, ev1}, {"m-sms-2", at, ev2}])
    assert merged["message"]["message_transport"] == "sms"

    # Mixed burst: prefer non-SMS transport if any message in the burst arrived over iMessage.
    sms_reply =
      received(
        "m-sms-reply",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "ask"},
        at
      )
      |> Map.put("parentMessageId", "pho_msg_parent")
      |> Map.put("metadata", %{"transport" => "sms"})

    imsg_followup =
      received("m-imsg-2", @alice, %{"type" => "text", "format" => "plain", "text" => "pic"}, at)
      |> Map.put("metadata", %{"transport" => "imessage"})

    assert {:ok, ev_sms_reply} = PhotonIMessage.to_event(sms_reply)
    assert {:ok, ev_imsg_followup} = PhotonIMessage.to_event(imsg_followup)

    mixed =
      IMessagePhotonRuntime.merge([
        {"m-sms-reply", at, ev_sms_reply},
        {"m-imsg-2", at, ev_imsg_followup}
      ])

    assert mixed["message"]["message_id"] == "m-sms-reply"
    assert mixed["message"]["message_transport"] == "imessage"
  end

  test "a pushed Message is handled before it is listed, and once", %{
    workspace: workspace,
    session: session
  } do
    SystemsRuntime.put_env(:comma_web, :photon_test_mode, "dedicated")

    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [
      %{"resourceId" => "pho_res_1", "detail" => %{"phoneNumber" => @line}}
    ])

    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"transport" => "photon"})
      |> json(201)

    message =
      received(
        "m-pushed",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => attempt["code"]},
        DateTime.to_iso8601(SystemsClock.utc_now())
      )

    body =
      Jason.encode!(%{
        "type" => "message.received",
        "data" => %{"object" => Map.put(message, "platform", "imessage")}
      })

    assert %{"id" => "m-pushed"} = pushed = PhotonIMessage.webhook_message(body)
    refute PhotonIMessage.webhook_message(~s({ "type": "message.received", "data": {} }))
    refute PhotonIMessage.webhook_message("not json")

    # The list does not answer: the Message still binds.
    SystemsRuntime.put_env(:comma_web, :photon_test_list_status, 502)
    assert :ok = IMessagePhotonRuntime.run_once(pushed: [pushed])
    assert %{sender_handle: @alice} = IMessageLinks.get_link(workspace["id"])
    assert [_connected, _contact_card, _caption] = drain_sends()

    # The same Message listed later is not handled again.
    SystemsRuntime.put_env(:comma_web, :photon_test_list_status, 200)
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [message])
    assert :ok = IMessagePhotonRuntime.run_once()
    assert [] = drain_sends()

    # A verified push still runs when the API list returns 200 with an empty page.
    pushed_200 =
      received(
        "m-pushed-200",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "hello from push"},
        DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 1, :second))
      )

    SystemsRuntime.put_env(:comma_web, :photon_test_list_status, 200)
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [])
    assert {:hold, _} = IMessagePhotonRuntime.run_once(pushed: [pushed_200])
    SystemsClock.run_for(2_100)
    assert :ok = IMessagePhotonRuntime.run_once(pushed: [pushed_200])
    settle_receive({:router_input, _agent, payload, _opts})
    assert inspect(payload) =~ "hello from push"
  end

  test "a pushed Message stays until a pass handles it" do
    ref = make_ref()

    running = %{
      task: %{ref: ref},
      kind: :poke,
      failures: 0,
      again: false,
      busy: 0,
      timer: nil,
      pushed: %{},
      passing: ["m-old"]
    }

    message = %{"id" => "m-new"}

    assert {:noreply, state} = IMessagePhotonRuntime.handle_info({:webhook, message}, running)
    assert state.again
    assert state.pushed == %{"m-new" => message}

    state = %{state | again: false, passing: ["m-new"]}

    assert {:noreply, %{pushed: kept}} =
             IMessagePhotonRuntime.handle_info({ref, {:hold, 1_000}}, state)

    assert Map.has_key?(kept, "m-new")

    assert {:noreply, %{pushed: kept}} =
             IMessagePhotonRuntime.handle_info({ref, {:error, :failed}}, state)

    assert Map.has_key?(kept, "m-new")

    assert {:noreply, %{pushed: pushed}} = IMessagePhotonRuntime.handle_info({ref, :ok}, state)
    assert pushed == %{}
  end

  test "receiver reads received Messages once across overlapping passes", %{
    workspace: workspace,
    user: user
  } do
    {:ok, attempt} =
      IMessageIntegration.start_connect(user, %{}, workspace["id"], %{"handle" => @alice})

    now = SystemsClock.utc_now() |> DateTime.to_iso8601()

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [
      received(
        "m1",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => attempt["code"]},
        now
      ),
      received("m2", @alice, %{"type" => "message.read"}, now),
      received("m3", @alice, %{"type" => "text", "format" => "plain", "text" => "first"}, now)
    ])

    assert :ok = IMessagePhotonRuntime.run_once()
    settle_receive({:photon_list, query})
    assert query["direction"] == "received" and query["order"] == "asc"
    assert IMessageLinks.get_link(workspace["id"]).transport == "photon"
    settle_receive({:router_input, _, payload, _})
    assert inspect(payload) =~ "first"
    assert IMessagePhotonRuntime.online?()

    # The next list still returns the same Messages inside the overlap.
    assert :ok = IMessagePhotonRuntime.run_once()
    settle_receive({:photon_list, _})
    settle_refute_receive({:router_input, _, _, _})
    assert [_confirmation, _contact_card, _caption] = drain_sends()
  end

  test "image in and out; refused and unacknowledged sends", %{workspace: workspace, user: user} do
    {:ok, attempt} =
      IMessageIntegration.start_connect(user, %{}, workspace["id"], %{"handle" => @alice})

    assert :ok = IMessageIntegration.handle_event(event("m1", @alice, attempt["code"]))
    flush_requests()
    link = IMessageLinks.get_link(workspace["id"])

    {:ok, image} =
      PhotonIMessage.to_event(
        received("m2", @alice, %{"type" => "attachment", "attachmentId" => "att-in"}, nil)
      )

    assert :ok = IMessageIntegration.handle_event(image)
    settle_receive({:published, agent, path, ref})
    assert path =~ "/imessage/attachments/" and path =~ "in.png"
    refute path =~ ".."
    assert {:ok, "test image bytes"} = SalixStore.Blob.get(agent, ref)
    settle_receive({:router_input, ^agent, _payload, _})

    params = %{"chat_id" => @space, "path" => "/result.png", "caption" => "ignored"}

    assert {:ok, _} =
             SalixIM.Provider.call_api(agent, "imessage", "imessage.send_image", %{
               "connect_id" => link.connect_id,
               "params" => params
             })

    settle_receive({:photon, "POST", "/attachments", upload, _})
    assert upload =~ "result image bytes" and upload =~ ~s("filename":"result.png")

    assert [%{"content" => %{"type" => "attachment", "attachmentId" => "att-out"}}] =
             Enum.map(drain_sends(), &Jason.decode!/1)

    for {response, code, requests} <- [
          {{403, %{"code" => "SHARED_LINE_INBOUND_REQUIRED"}}, "imessage_send_rejected", 1},
          {{502, %{"code" => "UPSTREAM_FAILURE"}}, "imessage_delivery_unknown", 3},
          {{202, %{}}, "imessage_delivery_unknown", 1}
        ] do
      SystemsRuntime.put_env(:comma_web, :photon_test_send_response, response)

      assert {:error, %{"code" => ^code, "retryable" => false}} =
               SalixIM.Provider.call_api(agent, "imessage", "imessage.send_message", %{
                 "connect_id" => link.connect_id,
                 "params" => %{"chat_id" => @space, "text" => "hello"}
               })

      assert length(drain_sends()) == requests
    end
  end

  test "an unanswered send is repeated with its idempotency key", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    connect_id = IMessageLinks.get_link(workspace["id"]).connect_id

    for unanswered <- [
          {502, %{"code" => "UPSTREAM_FAILURE"}},
          {409, %{"code" => "IDEMPOTENCY_REQUEST_IN_PROGRESS"}}
        ] do
      SystemsRuntime.put_env(:comma_web, :photon_test_send_response, [unanswered])

      assert {:ok, %{"message_id" => "pho_msg_sent"}} =
               imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "hello"})

      settle_receive({:photon, "POST", "/messages", first, [key]})
      settle_receive({:photon, "POST", "/messages", ^first, [^key]})
      assert [] = drain_sends()
    end

    # Photon never says whether it took the send: the outcome stays unknown.
    SystemsRuntime.put_env(
      :comma_web,
      :photon_test_send_response,
      {409, %{"code" => "IDEMPOTENCY_REQUEST_IN_PROGRESS"}}
    )

    assert {:error, %{"code" => "imessage_delivery_unknown", "delivery_status" => "unknown"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "hello"})

    assert [_, _, _] = drain_sends()
  end

  test "a text with an unknown outcome is sent again only when Photon does not have it", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    connect_id = IMessageLinks.get_link(workspace["id"]).connect_id
    unanswered = {502, %{"code" => "UPSTREAM_FAILURE"}}
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, unanswered)

    assert {:error, %{"code" => "imessage_delivery_unknown", "resend_token" => token}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "hello"})

    settle_receive({:photon, "POST", "/messages", body, [key]})
    drain_sends()
    resend = %{"text" => "hello", "resend_token" => token}

    # Photon has the text: nothing is sent.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, [])

    SystemsRuntime.put_env(:comma_web, :photon_test_sent, [
      %{
        "id" => "pho_msg_first",
        "status" => "dispatched",
        "space" => %{"id" => @space},
        "sentBy" => %{"id" => @agent_user},
        "content" => %{"type" => "text", "format" => "plain", "text" => "hello"}
      }
    ])

    assert {:ok, %{"message_id" => "pho_msg_first", "resend" => "already_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", resend)

    assert [] = drain_sends()

    # Photon does not have it: one request with the key and body of the first send.
    SystemsRuntime.put_env(:comma_web, :photon_test_sent, [])

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", resend)

    settle_receive({:photon, "POST", "/messages", ^body, [^key]})
    assert [] = drain_sends()

    # Another text with the token: Photon refuses the key, and the text goes as a new send.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, [
      {422, %{"code" => "IDEMPOTENCY_KEY_REUSED"}}
    ])

    assert {:ok, %{"message_id" => "pho_msg_sent", "resend" => "sent_as_new_text"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "another text",
               "resend_token" => token
             })

    settle_receive({:photon, "POST", "/messages", _refused, [^key]})
    settle_receive({:photon, "POST", "/messages", sent_as_new, [new_key]})
    assert new_key != key
    assert %{"content" => %{"text" => "another text"}} = Jason.decode!(sent_as_new)
    assert [] = drain_sends()

    assert {:error, %{"code" => "imessage_resend_token_invalid", "delivery_status" => "not_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "hello",
               "resend_token" => "not-a-token"
             })

    assert [] = drain_sends()
  end

  test "a refused inline reply sends one ordinary message and reports the downgrade", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    connect_id = IMessageLinks.get_link(workspace["id"]).connect_id

    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent: replies_unsupported(),
      without_parent: nil
    })

    for {api, params} <- [
          {"imessage.send_message", %{"text" => "The blue plan."}},
          {"imessage.send_image", %{"path" => "/result.png"}},
          {"imessage.send_file", %{"path" => "/clip.mp4"}}
        ] do
      assert {:ok, %{"message_id" => "pho_msg_sent", "reply_fallback" => "ordinary_message"}} =
               imessage_call(
                 agent,
                 connect_id,
                 api,
                 Map.put(params, "reply_to_message_id", "pho_msg_mine")
               )

      settle_receive({:photon, "POST", "/messages", rejected, [first_key]})
      settle_receive({:photon, "POST", "/messages", accepted, [second_key]})
      assert first_key != second_key
      rejected = Jason.decode!(rejected)
      assert rejected["parentMessageId"] == "pho_msg_mine"
      assert Jason.decode!(accepted) == Map.delete(rejected, "parentMessageId")
      assert [] = drain_sends()
    end

    {:ok, manual} = SalixIM.Provider.provider_manual("imessage", agent)

    assert Enum.map(manual["apis"], & &1["name"]) ==
             ["imessage.send_message", "imessage.send_image", "imessage.send_file"]

    for api <- manual["apis"] do
      assert Map.has_key?(api["parameters"], "reply_to_message_id")
      refute Map.has_key?(api["parameters"], "caption")
    end

    # An uncertain ordinary send is repeated only with its own key, then stays unknown.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent: replies_unsupported(),
      without_parent: {502, %{"code" => "UPSTREAM_FAILURE"}}
    })

    assert {:error, %{"code" => "imessage_delivery_unknown", "retryable" => false}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "One Message at most.",
               "reply_to_message_id" => "pho_msg_mine"
             })

    assert [_refused_reply, _, _, _] = drain_sends()
  end

  test "unsupported reactions and other reply failures send nothing else", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    connect_id = IMessageLinks.get_link(workspace["id"]).connect_id
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, replies_unsupported())

    assert {:error,
            %{
              "code" => "imessage_reaction_unsupported",
              "delivery_status" => "not_sent",
              "retryable" => false,
              "provider_request_id" => "pho_req_reply_refused"
            }} =
             imessage_call(agent, connect_id, "imessage.react", %{
               "emoji" => "👍",
               "message_id" => "pho_msg_mine"
             })

    assert [_] = drain_sends()

    SystemsRuntime.put_env(
      :comma_web,
      :photon_test_send_response,
      {422, %{"code" => "UNSUPPORTED_CONTENT", "detail" => "Cannot be sent to this Space."}}
    )

    assert {:error, %{"code" => "imessage_reaction_unsupported", "delivery_status" => "not_sent"}} =
             imessage_call(agent, connect_id, "imessage.react", %{
               "emoji" => "👍",
               "message_id" => "pho_msg_mine"
             })

    assert [_] = drain_sends()

    assert {:error, %{"code" => "imessage_reaction_unsupported", "delivery_status" => "not_sent"}} =
             imessage_call(agent, connect_id, "imessage.react", %{
               "emoji" => "👍",
               "message_id" => "pho_msg_mine",
               "remove" => true
             })

    assert [] = drain_sends()

    for {response, code, requests} <- [
          {{409, %{"code" => "SPACE_NOT_SENDABLE", "detail" => "Space is not active"}},
           "imessage_send_rejected", 1},
          {{502, %{"code" => "UPSTREAM_FAILURE"}}, "imessage_delivery_unknown", 3},
          {{200,
            %{
              "id" => "pho_msg_replayed_422",
              "status" => "failed",
              "failure" => %{
                "code" => "MESSAGE_TYPE_UNSUPPORTED",
                "status" => 422,
                "title" => "Message Type Unsupported",
                "detail" => "Unsupported reply target."
              }
            }}, "imessage_send_rejected", 1},
          {{202,
            %{
              "id" => "pho_msg_replayed_504",
              "status" => "failed",
              "failure" => %{
                "code" => "MESSAGE_SUBMISSION_UNKNOWN",
                "status" => 504,
                "title" => "Message Submission Unknown"
              }
            }}, "imessage_delivery_unknown", 1}
        ] do
      SystemsRuntime.put_env(:comma_web, :photon_test_send_response, response)

      assert {:error, %{"code" => ^code, "retryable" => false}} =
               imessage_call(agent, connect_id, "imessage.send_message", %{
                 "text" => "Do not send twice.",
                 "reply_to_message_id" => "pho_msg_mine"
               })

      assert length(drain_sends()) == requests
    end
  end

  defp replies_unsupported do
    {409,
     %{
       "code" => "SPACE_NOT_SENDABLE",
       "detail" => "Replies are not supported for this Space",
       "requestId" => "pho_req_reply_refused"
     }}
  end

  test "replies inline, reacts, and quotes the message a reply names", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    connect_id = IMessageLinks.get_link(workspace["id"]).connect_id
    call = fn api, params -> imessage_call(agent, connect_id, api, params) end

    # An inline reply names a Message of this Space as its parent.
    assert {:ok, _} =
             call.("imessage.send_message", %{
               "text" => "The blue plan.",
               "reply_to_message_id" => "pho_msg_mine"
             })

    settle_receive({:photon, "GET", "/messages/pho_msg_mine", _, _})
    assert [reply] = drain_sends()

    assert %{"parentMessageId" => "pho_msg_mine", "content" => %{"text" => "The blue plan."}} =
             Jason.decode!(reply)

    # Without a target the answer is an ordinary message, as on Telegram.
    assert {:ok, _} = call.("imessage.send_message", %{"text" => "Done."})
    assert [plain] = drain_sends()
    refute Map.has_key?(Jason.decode!(plain), "parentMessageId")

    # A Message of another Space, or none at all, sends nothing.
    for target <- ["pho_msg_elsewhere", "pho_msg_missing"] do
      assert {:error, reason} =
               call.("imessage.send_message", %{"text" => "x", "reply_to_message_id" => target})

      assert reason =~ "this chat"
      assert [] = drain_sends()
    end

    # A tapback on a named Message; without a source message the target is required.
    assert {:ok, _} =
             call.("imessage.react", %{"emoji" => "❤️", "message_id" => "pho_msg_mine"})

    assert [reaction] = drain_sends()

    assert %{
             "parentMessageId" => "pho_msg_mine",
             "content" => content
           } = Jason.decode!(reaction)

    assert content == %{"type" => "reaction", "reaction" => "❤️"}

    assert {:error, reason} = call.("imessage.react", %{"emoji" => "👍"})
    assert reason =~ "message_id is required"
    assert [] = drain_sends()

    # The person replies to Comma's earlier question: the quote comes first, as context.
    reply_event =
      received("m10", @alice, %{"type" => "text", "format" => "plain", "text" => "this one"}, nil)
      |> Map.put("parentMessageId", "pho_msg_parent")
      |> PhotonIMessage.to_event()
      |> elem(1)

    assert :ok = IMessageIntegration.handle_event(reply_event)
    settle_receive({:router_input, ^agent, payload, _})

    assert inspect(payload) =~
             "[Replying to message pho_msg_parent by Comma: Which plan do you want?]\\nthis one"

    lost =
      received("m11", @alice, %{"type" => "text", "format" => "plain", "text" => "and this"}, nil)
      |> Map.put("parentMessageId", "pho_msg_missing")
      |> PhotonIMessage.to_event()
      |> elem(1)

    assert :ok = IMessageIntegration.handle_event(lost)
    settle_receive({:router_input, ^agent, payload, _})

    assert inspect(payload) =~
             "[Replying to message pho_msg_missing: the original is unavailable]"

    # A real Photon reply can omit its parent ID. Never substitute a recent message.
    assert :ok = IMessageIntegration.handle_event(event("m12", @alice, "What did I quote?"))
    settle_receive({:router_input, ^agent, payload, _})
    assert inspect(payload) =~ "[iMessage reply target: not supplied by Photon]"
    refute inspect(payload) =~ "Which plan do you want?"
  end

  test "untargeted sends stay in the iMessage reply thread when the inbound origin has a parent",
       %{
         workspace: workspace,
         user: user
       } do
    agent = bind(workspace, user)
    connect_id = IMessageLinks.get_link(workspace["id"]).connect_id

    threaded_origin = %{
      "provider" => "imessage",
      "source_actor_type" => "provider_user",
      "source_message_id" => "im_provider:imessage:#{connect_id}:pho_msg_thread_user",
      "provider_context" => %{
        "connect_id" => connect_id,
        "chat_id" => @space,
        "message_id" => "pho_msg_thread_user",
        "reply_to_message_id" => "pho_msg_parent"
      }
    }

    plain_origin =
      update_in(threaded_origin, ["provider_context"], &Map.delete(&1, "reply_to_message_id"))

    other_connect_origin =
      put_in(threaded_origin, ["provider_context", "connect_id"], "imc1_other")

    call_with_origin = fn origin, api, params ->
      SalixIM.Provider.call_api(agent, "imessage", api, %{
        "connect_id" => connect_id,
        "params" => Map.put(params, "chat_id", @space),
        "tool_context" => %{"acting" => SalixStore.ActingPerson.encode({:person, origin, nil})}
      })
    end

    # Untargeted text, image, and file sends default to the threaded inbound message.
    for {api, params} <- [
          {"imessage.send_message", %{"text" => "Staying in thread."}},
          {"imessage.send_image", %{"path" => "/result.png"}},
          {"imessage.send_file", %{"path" => "/clip.mp4"}}
        ] do
      assert {:ok,
              %{"message_id" => "pho_msg_sent", "reply_to_message_id" => "pho_msg_thread_user"}} =
               call_with_origin.(threaded_origin, api, params)

      assert [sent] = drain_sends()
      assert Jason.decode!(sent)["parentMessageId"] == "pho_msg_thread_user"
    end

    # Explicit reply_to_message_id still overrides the threaded default.
    assert {:ok, %{"message_id" => "pho_msg_sent", "reply_to_message_id" => "pho_msg_mine"}} =
             call_with_origin.(threaded_origin, "imessage.send_message", %{
               "text" => "Specific target.",
               "reply_to_message_id" => "pho_msg_mine"
             })

    settle_receive({:photon, "GET", "/messages/pho_msg_mine", _, _})
    assert [explicit] = drain_sends()
    assert Jason.decode!(explicit)["parentMessageId"] == "pho_msg_mine"

    # Explicit or threaded SMS targets omit parentMessageId so Photon does not 422 reject.
    assert {:ok, sms_explicit_result} =
             call_with_origin.(plain_origin, "imessage.send_message", %{
               "text" => "Plain over SMS.",
               "reply_to_message_id" => "pho_msg_sms"
             })

    settle_receive({:photon, "GET", "/messages/pho_msg_sms", _, _})
    refute Map.has_key?(sms_explicit_result, "reply_to_message_id")
    assert [sms_explicit] = drain_sends()
    refute Map.has_key?(Jason.decode!(sms_explicit), "parentMessageId")

    sms_threaded_origin =
      put_in(threaded_origin, ["provider_context", "message_transport"], "sms")

    assert {:ok, sms_threaded_result} =
             call_with_origin.(sms_threaded_origin, "imessage.send_message", %{
               "text" => "No thread on SMS."
             })

    refute Map.has_key?(sms_threaded_result, "reply_to_message_id")
    assert [sms_threaded] = drain_sends()
    refute Map.has_key?(Jason.decode!(sms_threaded), "parentMessageId")

    # Non-threaded origins and other connects keep ordinary untargeted sends.
    for origin <- [plain_origin, other_connect_origin] do
      assert {:ok, sent_result} =
               call_with_origin.(origin, "imessage.send_message", %{"text" => "Plain answer."})

      refute Map.has_key?(sent_result, "reply_to_message_id")
      assert [plain] = drain_sends()
      refute Map.has_key?(Jason.decode!(plain), "parentMessageId")
    end

    # Explicit resend_token retries keep the token's original parent instead of the new thread origin.
    SystemsRuntime.put_env(
      :comma_web,
      :photon_test_send_response,
      {503, %{"code" => "UNAVAILABLE"}}
    )

    assert {:error, %{"code" => "imessage_delivery_unknown", "resend_token" => token}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "Retry plain."})

    assert [_ | _] = drain_sends()

    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, nil)
    SystemsRuntime.put_env(:comma_web, :photon_test_sent, [])

    assert {:ok, resend_result} =
             call_with_origin.(threaded_origin, "imessage.send_message", %{
               "text" => "Retry plain.",
               "resend_token" => token
             })

    refute Map.has_key?(resend_result, "reply_to_message_id")
    assert [resent] = drain_sends()
    refute Map.has_key?(Jason.decode!(resent), "parentMessageId")

    # Refused inline replies still fall back cleanly to ordinary sends.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent: replies_unsupported(),
      without_parent: {202, %{"id" => "pho_msg_sent", "status" => "dispatched"}}
    })

    assert {:ok, fallback_result} =
             call_with_origin.(threaded_origin, "imessage.send_message", %{"text" => "Fallback."})

    assert fallback_result["reply_fallback"] == "ordinary_message"
    refute Map.has_key?(fallback_result, "reply_to_message_id")
    assert [rejected, accepted] = drain_sends()
    assert Jason.decode!(rejected)["parentMessageId"] == "pho_msg_thread_user"
    refute Map.has_key?(Jason.decode!(accepted), "parentMessageId")
  end

  test "burst merge keeps the threaded message id when a follow-up in the burst carries parentMessageId",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    image_at = SystemsClock.utc_now()
    text_at = DateTime.add(image_at, 150, :millisecond)

    image =
      received(
        "pho_msg_00000000000000000000000011",
        @alice,
        %{"type" => "attachment", "attachmentId" => "att-in"},
        DateTime.to_iso8601(image_at)
      )

    text =
      received(
        "pho_msg_00000000000000000000000012",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "Look at this"},
        DateTime.to_iso8601(text_at)
      )
      |> Map.put("parentMessageId", "pho_msg_parent")

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [image, text])
    assert {:hold, _} = IMessagePhotonRuntime.run_once()
    SystemsClock.run_for(2_100)
    assert :ok = IMessagePhotonRuntime.run_once()

    settle_receive({:router_input, ^agent, payload, _opts})
    assert payload.trusted_origin["provider_context"]["reply_to_message_id"] == "pho_msg_parent"

    assert payload.trusted_origin["provider_context"]["message_id"] ==
             "pho_msg_00000000000000000000000012"
  end

  test "an image and its text sent together reach the Agent as one input", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    image_at = SystemsClock.utc_now()
    text_at = DateTime.add(image_at, 150, :millisecond)

    image =
      received(
        "pho_msg_00000000000000000000000001",
        @alice,
        %{"type" => "attachment", "attachmentId" => "att-in"},
        DateTime.to_iso8601(image_at)
      )

    text =
      received(
        "pho_msg_00000000000000000000000002",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "这是啥"},
        DateTime.to_iso8601(text_at)
      )

    # The first pass sees only the image; the next one sees the text as well.
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [image])
    assert {:hold, _} = IMessagePhotonRuntime.run_once()
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [image, text])
    assert {:hold, wait} = IMessagePhotonRuntime.run_once()
    assert wait <= 2_000
    settle_refute_receive({:router_input, _, _, _})

    SystemsClock.run_for(2_100)
    assert :ok = IMessagePhotonRuntime.run_once()
    settle_receive({:router_input, ^agent, payload, opts})
    assert inspect(payload) =~ "这是啥"
    assert inspect(payload) =~ "/imessage/attachments/"
    assert opts[:source_message_id] =~ "burst:"

    # Home shows the image from the Router's copy of it.
    group = workspace["default_group_id"]
    {:ok, chat} = SalixIM.RouterConversationInput.ensure(group)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(group, chat["conversation_id"])

    assert [%{"platform_message" => %{"agent_id" => ^agent, "content" => content}}] =
             Enum.filter(messages, &is_map(&1["platform_message"]))

    assert [%{"type" => "text", "text" => "这是啥"}, %{"type" => "image"} = image] = content
    assert image["mime_type"] == "image/png"
    assert {:ok, "test image bytes"} = SalixStore.Blob.get(agent, image["blob_ref"])

    # Both Messages are checkpointed: the next pass delivers nothing.
    assert :ok = IMessagePhotonRuntime.run_once()
    settle_refute_receive({:router_input, _, _, _})

    # A later burst must retain real-length IDs from the overlap and its hold.
    later =
      received(
        "pho_msg_00000000000000000000000003",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "Next question"},
        DateTime.to_iso8601(SystemsClock.utc_now())
      )

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [image, text, later])
    assert {:hold, _} = IMessagePhotonRuntime.run_once()
    SystemsClock.run_for(2_100)
    assert :ok = IMessagePhotonRuntime.run_once()
    settle_receive({:router_input, ^agent, next_payload, _})
    assert inspect(next_payload) =~ "Next question"
    refute inspect(next_payload) =~ "这是啥"
    assert :ok = IMessagePhotonRuntime.run_once()
    settle_refute_receive({:router_input, _, _, _})
  end

  test "a video goes out as one streamed upload; an oversized file sends nothing", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    connect_id = IMessageLinks.get_link(workspace["id"]).connect_id

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_file", %{
               "path" => "/clip.mp4"
             })

    settle_receive({:photon, "POST", "/attachments", upload, _})
    [_preamble, meta, file | _] = String.split(upload, ~r/--[0-9a-f]{32}(--)?\r\n/)
    [_headers, meta] = String.split(meta, "\r\n\r\n", parts: 2)

    assert Jason.decode!(String.trim_trailing(meta, "\r\n")) == %{
             "contentType" => "video/mp4",
             "sizeBytes" => 11,
             "filename" => "clip.mp4"
           }

    assert file == "content-type: video/mp4\r\n\r\nvideo bytes\r\n"

    assert [attachment] = Enum.map(drain_sends(), &Jason.decode!/1)
    assert attachment["content"] == %{"type" => "attachment", "attachmentId" => "att-out"}

    # The workspace size refuses the file before any byte is read or sent.
    flush_requests()

    assert {:error,
            %{
              "code" => "imessage_file_too_large",
              "delivery_status" => "not_sent",
              "retryable" => false
            }} = imessage_call(agent, connect_id, "imessage.send_file", %{"path" => "/huge.mp4"})

    settle_refute_receive({:photon, "POST", _, _, _})
    refute_received :huge_file_read
  end

  test "a video and its text reach the Agent as one input; an oversized file is named, not read",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    video_at = SystemsClock.utc_now()

    video =
      received(
        "pho_msg_00000000000000000000000011",
        @alice,
        %{"type" => "attachment", "attachmentId" => "att-video"},
        DateTime.to_iso8601(video_at)
      )

    text =
      received(
        "pho_msg_00000000000000000000000012",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "Watch this"},
        DateTime.to_iso8601(DateTime.add(video_at, 150, :millisecond))
      )

    SystemsRuntime.put_env(:comma_web, :photon_test_received, [video, text])
    assert {:hold, _} = IMessagePhotonRuntime.run_once()
    SystemsClock.run_for(2_100)
    assert :ok = IMessagePhotonRuntime.run_once()

    settle_receive({:published, ^agent, path, ref})
    assert path =~ "/imessage/attachments/" and path =~ "IMG_0001.MOV"
    assert {:ok, "test video bytes"} = SalixStore.Blob.get(agent, ref)
    settle_receive({:router_input, ^agent, payload, opts})
    assert opts[:source_message_id] =~ "burst:"
    assert inspect(payload) =~ "Watch this"
    assert inspect(payload) =~ path
    assert inspect(payload) =~ "video/quicktime"
    settle_refute_receive({:router_input, _, _, _})

    # A voice memo alone is named by its kind. An oversized file is not downloaded.
    for {id, attachment_id, placeholder} <- [
          {"pho_msg_00000000000000000000000013", "att-voice", "[iMessage audio]"},
          {"pho_msg_00000000000000000000000014", "att-big", "[iMessage video]"}
        ] do
      {:ok, event} =
        PhotonIMessage.to_event(
          received(id, @alice, %{"type" => "attachment", "attachmentId" => attachment_id}, nil)
        )

      assert :ok = IMessageIntegration.handle_event(event)
      settle_receive({:router_input, ^agent, payload, _})
      assert inspect(payload) =~ placeholder

      if attachment_id == "att-big" do
        assert inspect(payload) =~ "size_limit"
        assert inspect(payload) =~ "long.mp4"
        settle_refute_receive({:published, _, _, _})
        refute_received {:photon, "GET", "/attachments/att-big/content", _, _}
      else
        assert_received {:published, ^agent, voice_path, _}
        assert voice_path =~ "audio.caf"
      end
    end
  end

  test "Photon parse_content handles app cards and stickers, and fetch_image_for_model streams bounded static images only" do
    assert {app_text, [%{"attachment_id" => "att-app-1"}], []} =
             PhotonIMessage.parse_content(%{
               "type" => "app",
               "url" => "https://x.com/shizidada/status/1",
               "fallbackText" => "Hongqiao Airport",
               "layout" => %{
                 "title" => "Hongqiao Airport",
                 "subtitle" => "Taxi queue",
                 "imageAttachmentId" => "att-app-1"
               }
             })

    assert app_text == "Hongqiao Airport — Taxi queue — https://x.com/shizidada/status/1"

    assert {nil, [%{"attachment_id" => "att-sticker-1"}], []} =
             PhotonIMessage.parse_content(%{
               "type" => "sticker",
               "attachmentId" => "att-sticker-1"
             })

    flush_requests()

    assert {:ok, "test image bytes"} = PhotonIMessage.download_attachment_bytes("att-in", 64)

    assert {:error, {:size_limit, 16, 8}} = PhotonIMessage.download_attachment_bytes("att-in", 8)

    flush_requests()

    assert {:ok, %{attachment_id: "att-in", mime: "image/png", data: "test image bytes"}} =
             PhotonIMessage.fetch_image_for_model("att-in")

    assert_received {:photon, "GET", "/attachments/att-in", "", _}
    assert_received {:photon, "GET", "/attachments/att-in/content", "", _}

    # Non-images, GIFs, and oversized attachments are rejected from metadata without downloading bytes.
    assert {:error, :unsupported_format} = PhotonIMessage.fetch_image_for_model("att-video")
    assert {:error, :unsupported_format} = PhotonIMessage.fetch_image_for_model("att-gif")
    assert {:error, :oversized} = PhotonIMessage.fetch_image_for_model("att-big")
    refute_received {:photon, "GET", "/attachments/att-video/content", _, _}
    refute_received {:photon, "GET", "/attachments/att-gif/content", _, _}
    refute_received {:photon, "GET", "/attachments/att-big/content", _, _}

    flush_requests()

    # fetch_media_for_model extracts video keyframes, keeps raw bytes for VFS staging,
    # and reports explicit unreadable metadata without downloading oversized or non-visual files.
    assert {:ok,
            %{kind: :image, attachment_id: "att-in", mime: "image/png", data: "test image bytes"}} =
             PhotonIMessage.fetch_media_for_model("att-in")

    assert {:ok,
            %{
              kind: :video,
              attachment_id: "att-video",
              mime: "video/quicktime",
              name: "IMG_0001.MOV",
              duration_ms: 8_400,
              has_audio?: true,
              raw_bytes: "test video bytes",
              frames: [%{timestamp_ms: 2_100, mime: "image/jpeg", data: "frame-1"}]
            }} =
             PhotonIMessage.fetch_media_for_model("att-video",
               extract_video_frames: fn "test video bytes", "video/quicktime", [max_frames: 4] ->
                 {:ok,
                  %{
                    frames: [%{timestamp_ms: 2_100, mime: "image/jpeg", data: "frame-1"}],
                    duration_ms: 8_400,
                    has_audio?: true,
                    mime: "video/quicktime",
                    size_bytes: 16
                  }}
               end
             )

    assert_received {:photon, "GET", "/attachments/att-video/content", "", _}

    assert {:unreadable, %{kind: "video", name: "long.mp4", reason: :oversized}} =
             PhotonIMessage.fetch_media_for_model("att-big")

    assert {:unreadable, %{kind: "pdf", name: "spec.pdf", reason: :unsupported_format}} =
             PhotonIMessage.fetch_media_for_model("att-pdf")

    assert {:unreadable, %{kind: "gif", name: "party.gif", reason: :unsupported_format}} =
             PhotonIMessage.fetch_media_for_model("att-gif")

    refute_received {:photon, "GET", "/attachments/att-big/content", _, _}
    refute_received {:photon, "GET", "/attachments/att-pdf/content", _, _}
    refute_received {:photon, "GET", "/attachments/att-gif/content", _, _}

    # Video extraction failures keep raw_bytes so priority videos can still be staged to VFS.
    assert {:unreadable,
            %{
              kind: "video",
              name: "IMG_0001.MOV",
              reason: :video_preview_timeout,
              raw_bytes: "test video bytes"
            }} =
             PhotonIMessage.fetch_media_for_model("att-video",
               extract_video_frames: fn _, _, _ -> {:error, :video_preview_timeout} end
             )

    # Skipping frame extraction when preview budget is full still returns raw_bytes without invoking ffmpeg.
    assert {:unreadable,
            %{
              kind: "video",
              name: "IMG_0001.MOV",
              reason: :preview_budget_exceeded,
              raw_bytes: "test video bytes"
            }} =
             PhotonIMessage.fetch_media_for_model("att-video",
               extract_frames: false,
               extract_video_frames: fn _, _, _ -> flunk("must not extract when disabled") end
             )

    # An expired post-download deadline skips extraction while preserving raw_bytes for VFS staging.
    expired_deadline = SystemsClock.monotonic_time(:millisecond) + 500

    assert {:unreadable,
            %{
              kind: "video",
              name: "IMG_0001.MOV",
              reason: :video_preview_timeout,
              raw_bytes: "test video bytes"
            }} =
             PhotonIMessage.fetch_media_for_model("att-video",
               deadline_ms: expired_deadline,
               extract_video_frames: fn _, _, _ ->
                 flunk("must not extract under 1s remaining")
               end
             )

    # A slow chunked download that outlives the overall deadline is aborted by run_bounded.
    slow_deadline = SystemsClock.monotonic_time(:millisecond) + 500

    assert {:unreadable, %{kind: "video", name: "slow.mov", reason: :timeout}} =
             PhotonIMessage.fetch_media_for_model("att-slow-video",
               deadline_ms: slow_deadline,
               extract_video_frames: fn _, _, _ ->
                 flunk("must not extract timed-out download")
               end
             )

    # to_event carries createdAt for downstream relative history age formatting.
    dated =
      received("msg-dated", @alice, %{"type" => "text", "text" => "hi"}, nil)
      |> Map.put("createdAt", "2026-12-28T06:39:54Z")

    assert {:ok, %{"message" => %{"created_at" => "2026-12-28T06:39:54Z"}}} =
             PhotonIMessage.to_event(dated)
  end

  test "three 502 message.failed webhooks pause Photon sends before HTTP upload/post until inbound message resets",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    now = DateTime.to_unix(SystemsClock.utc_now())
    created_at = DateTime.to_iso8601(SystemsClock.utc_now())

    for i <- 1..3 do
      payload =
        Jason.encode!(%{
          "type" => "message.failed",
          "data" => %{
            "object" => %{
              "id" => "pho_msg_502_#{i}",
              "platform" => "imessage",
              "status" => "failed",
              "createdAt" => created_at,
              "space" => %{"id" => @space},
              "content" => %{"type" => "text", "text" => "private link"},
              "failure" => %{
                "code" => "MESSAGE_DELIVERY_FAILED",
                "status" => 502,
                "title" => "Message Delivery Failed",
                "detail" => "iMessage couldn't deliver this message to the recipient."
              }
            }
          }
        })

      assert webhook(payload, now, sign(payload, now)).status == 200
    end

    # Text, image, and file sends are all blocked locally with zero Photon requests (no uploads either).
    assert {:error,
            %{
              "code" => "imessage_delivery_paused",
              "delivery_status" => "not_sent",
              "retryable" => false,
              "cooldown_tier" => 1,
              "retry_after_seconds" => retry_s
            }} = imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "push 1"})

    assert retry_s in 1799..1800

    assert {:error, %{"code" => "imessage_delivery_paused", "delivery_status" => "not_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_image", %{"path" => "/result.png"})

    assert {:error, %{"code" => "imessage_delivery_paused", "delivery_status" => "not_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_file", %{"path" => "/clip.mp4"})

    refute_received {:photon, "POST", "/messages", _, _}
    refute_received {:photon, "POST", "/attachments", _, _}

    # A new inbound message from the bound user immediately lifts the pause.
    assert :ok = IMessageIntegration.handle_event(event("m-resume", @alice, "hey?"))

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "back online"})

    assert_received {:photon, "POST", "/messages", _, _}
  end

  test "unanswered one-way outbound rate limit blocks the 21st send without HTTP, counts reply fallback once, and resets on inbound",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])

    # Reset the post-bind counter cleanly via an inbound message, then configure a small limit to test fallback + cap.
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 3)
    assert :ok = IMessageIntegration.handle_event(event("m-start", @alice, "start"))

    # Send 1: reply rejected with 422 -> plain fallback succeeds and counts as 1 logical send, not 2.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent: {422, %{"code" => "MESSAGE_TYPE_UNSUPPORTED"}},
      without_parent: {202, %{"id" => "pho_msg_plain", "status" => "dispatched"}}
    })

    assert {:ok, %{"message_id" => "pho_msg_plain", "reply_fallback" => "ordinary_message"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "one",
               "reply_to_message_id" => "pho_msg_parent"
             })

    SystemsRuntime.delete_env(:comma_web, :photon_test_send_response)
    flush_requests()

    # Sends 2 and 3 succeed; send 4 is locally rate-limited with zero Photon HTTP traffic.
    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "two"})

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "three"})

    flush_requests()

    assert {:error,
            %{
              "code" => "imessage_outbound_rate_limited",
              "delivery_status" => "not_sent",
              "retryable" => false,
              "unanswered_limit" => 3,
              "retry_after_seconds" => retry_s
            }} = imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "four"})

    assert retry_s > 0
    refute_received {:photon, "POST", "/messages", _, _}

    # Recipient replies -> unanswered counter resets immediately and next send succeeds.
    assert :ok = IMessageIntegration.handle_event(event("m-reply", @alice, "got it"))

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "after reply"})

    assert_received {:photon, "POST", "/messages", _, _}
  end

  test "changed-text resend_token cannot bypass unanswered cap while same-key retry at cap still runs",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 2)
    assert :ok = IMessageIntegration.handle_event(event("m-resend-cap-start", @alice, "start"))

    # Send 1 returns delivery_unknown with resend_token; Send 2 succeeds -> 2/2 slots used.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, [
      {202, %{}},
      {202, %{"id" => "pho_msg_2", "status" => "dispatched"}}
    ])

    assert {:error, %{"code" => "imessage_delivery_unknown", "resend_token" => token}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "original"})

    assert {:ok, %{"message_id" => "pho_msg_2"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "second"})

    flush_requests()
    SystemsRuntime.put_env(:comma_web, :photon_test_sent, [])

    # Retrying the exact same text/key at 2/2 still reaches Photon (existing slot, not 3rd slot).
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, [
      {202, %{"id" => "pho_msg_1", "status" => "dispatched"}}
    ])

    assert {:ok, %{"message_id" => "pho_msg_1"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "original",
               "resend_token" => token
             })

    assert_received {:photon, "POST", "/messages", _, _}
    flush_requests()

    # Presenting different text with the same token gets IDEMPOTENCY_KEY_REUSED and is then
    # blocked by the 2/2 cap instead of bypassing admission with a new send.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, [
      {422, %{"code" => "IDEMPOTENCY_KEY_REUSED"}}
    ])

    assert {:error,
            %{"code" => "imessage_outbound_rate_limited", "delivery_status" => "not_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "different text trying to bypass",
               "resend_token" => token
             })

    # Only the original token check POST reached Photon; no second POST for the changed text.
    assert_received {:photon, "POST", "/messages", _, _}
    refute_received {:photon, "POST", "/messages", _, _}
  end

  test "definite not_sent rejections release outbound quota so valid follow-up text still sends",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)
    assert :ok = IMessageIntegration.handle_event(event("m-not-sent-start", @alice, "start"))

    # A 422 unsupported reaction returns not_sent and must release the single slot.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, [
      {422, %{"code" => "UNSUPPORTED_CONTENT"}}
    ])

    assert {:error, %{"code" => "imessage_reaction_unsupported", "delivery_status" => "not_sent"}} =
             imessage_call(agent, connect_id, "imessage.react", %{
               "message_id" => "pho_msg_mine",
               "emoji" => "👍"
             })

    SystemsRuntime.delete_env(:comma_web, :photon_test_send_response)
    flush_requests()

    # The recommended ordinary text still gets the freed slot.
    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "plain text"})

    assert_received {:photon, "POST", "/messages", _, _}
  end

  test "post-connect pre-bind history replay does not wipe welcome sends, and direct provider rejects is_from_me",
       %{workspace: workspace, session: session} do
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 3)
    now = SystemsClock.utc_now()
    at = fn seconds -> now |> DateTime.add(seconds, :second) |> DateTime.to_iso8601() end

    text = fn id, handle, body, seconds ->
      received(id, handle, %{"type" => "text", "format" => "plain", "text" => body}, at.(seconds))
    end

    assert :ok = IMessageIntegration.handle_event(event("u-guard-1", @alice, "hello?"))
    assert [_guidance] = drain_sends()

    attempt =
      api(session, :post, path(workspace) <> "/connect", %{"handle" => @alice}) |> json(201)

    flush_requests()
    code = text.("u-guard-code", @alice, attempt["code"], 600)
    pre_bind = text.("u-guard-pre", @alice, "older question", 300)
    SystemsRuntime.put_env(:comma_web, :photon_test_received, [code, pre_bind])

    {:ok, code_event} = PhotonIMessage.to_event(code)
    assert :ok = IMessageIntegration.handle_event(code_event)
    assert [_welcome, _card, _caption] = drain_sends()
    settle_receive({:router_input, router, _payload, _opts})

    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])

    # Welcome + contact card + caption consumed all 3 slots; replaying pre_bind must NOT have cleared them.
    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(router, connect_id, "imessage.send_message", %{"text" => "fourth"})

    # Direct Provider.IMessage.inbound must reject is_from_me: true and keep the guard intact.
    {:ok, active_connect} =
      IMessageIntegration.active_connect(workspace, IMessageLinks.get_link(workspace["id"]))

    self_event = put_in(event("m-self", @alice, "echo"), ["message", "is_from_me"], true)

    assert {:error, :imessage_link_inconsistent} =
             SalixIM.Provider.IMessage.inbound(active_connect, self_event)

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(router, connect_id, "imessage.send_message", %{
               "text" => "still fourth"
             })
  end

  test "signed message.failed webhooks with missing createdAt or pre-inbound/pre-cooldown timestamps do not trip or escalate",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    now = SystemsClock.utc_now()
    now_unix = DateTime.to_unix(now)

    # 3 webhooks missing createdAt never pause the Space.
    for i <- 1..3 do
      payload =
        Jason.encode!(%{
          "type" => "message.failed",
          "data" => %{
            "object" => %{
              "id" => "pho_msg_no_date_#{i}",
              "platform" => "imessage",
              "status" => "failed",
              "space" => %{"id" => @space},
              "content" => %{"type" => "text", "text" => "private"},
              "failure" => %{"code" => "MESSAGE_DELIVERY_FAILED", "status" => 502}
            }
          }
        })

      assert webhook(payload, now_unix, sign(payload, now_unix)).status == 200
    end

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "still open"})

    flush_requests()

    # Inbound at T, followed by 3 delayed webhooks created 5s BEFORE T -> ignored, never pause.
    {:ok, inbound_ev} =
      PhotonIMessage.to_event(
        received(
          "m-inbound-boundary",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "ping"},
          DateTime.to_iso8601(now)
        )
      )

    assert :ok = IMessageIntegration.handle_event(inbound_ev)
    pre_inbound_iso = now |> DateTime.add(-5, :second) |> DateTime.to_iso8601()

    for i <- 1..3 do
      payload =
        Jason.encode!(%{
          "type" => "message.failed",
          "data" => %{
            "object" => %{
              "id" => "pho_msg_pre_in_#{i}",
              "platform" => "imessage",
              "status" => "failed",
              "createdAt" => pre_inbound_iso,
              "space" => %{"id" => @space},
              "content" => %{"type" => "text", "text" => "private"},
              "failure" => %{"code" => "MESSAGE_DELIVERY_FAILED", "status" => 502}
            }
          }
        })

      assert webhook(payload, now_unix, sign(payload, now_unix)).status == 200
    end

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "not paused"})
  end

  test "failed image upload releases its reserved slot and rate-limited media skips upload", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)
    assert :ok = IMessageIntegration.handle_event(event("m-upload-start", @alice, "start"))

    # A failing upload returns unavailable and must release the single reserved slot.
    SystemsRuntime.put_env(:comma_web, :photon_test_upload_status, 502)

    assert {:error, :imessage_image_unavailable} =
             imessage_call(agent, connect_id, "imessage.send_image", %{"path" => "/result.png"})

    assert_received {:photon, "POST", "/attachments", _, _}
    refute_received {:photon, "POST", "/messages", _, _}

    # With upload healthy again, the freed slot admits one image send.
    SystemsRuntime.delete_env(:comma_web, :photon_test_upload_status)

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_image", %{"path" => "/result.png"})

    assert_received {:photon, "POST", "/attachments", _, _}
    assert_received {:photon, "POST", "/messages", _, _}

    # At limit (1/1), another image/file send is rejected BEFORE uploading bytes to Photon.
    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(agent, connect_id, "imessage.send_image", %{"path" => "/result.png"})

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(agent, connect_id, "imessage.send_file", %{"path" => "/clip.mp4"})

    refute_received {:photon, "POST", "/attachments", _, _}
    refute_received {:photon, "POST", "/messages", _, _}
  end

  test "ambiguous plain fallback preserves exact resend_token key and single charge at limit", %{
    workspace: workspace,
    user: user
  } do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)
    assert :ok = IMessageIntegration.handle_event(event("m-fb-start", @alice, "start"))

    # Inline reply gets 422 MESSAGE_TYPE_UNSUPPORTED, plain fallback gets 202 without ID.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, %{
      with_parent: {422, %{"code" => "MESSAGE_TYPE_UNSUPPORTED"}},
      without_parent: {202, %{}}
    })

    assert {:error, %{"code" => "imessage_delivery_unknown", "resend_token" => token}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "fallback text",
               "reply_to_message_id" => "pho_msg_mine"
             })

    assert_received {:photon, "POST", "/messages", _reply_body, [reply_key]}
    assert_received {:photon, "POST", "/messages", _plain_body, [fallback_key]}
    assert reply_key != fallback_key

    # Retrying identical text with the returned token at limit 1/1 uses the exact fallback key
    # and keeps total occupancy at 1/1.
    SystemsRuntime.delete_env(:comma_web, :photon_test_send_response)
    SystemsRuntime.put_env(:comma_web, :photon_test_sent, [])

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "fallback text",
               "resend_token" => token
             })

    assert_received {:photon, "POST", "/messages", _retry_body, [^fallback_key]}

    # A new send is still blocked by the 1/1 cap (single charge preserved).
    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "extra"})

    refute_received {:photon, "POST", "/messages", _, _}
  end

  test "concurrent changed-text refusal cannot erase another caller's accepted send on the same key",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)
    assert :ok = IMessageIntegration.handle_event(event("m-race-start", @alice, "start"))

    # First obtain a valid resend_token for "orig", then clear the guard with an inbound message.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, {202, %{}})

    assert {:error, %{"code" => "imessage_delivery_unknown", "resend_token" => token}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "orig"})

    flush_requests()
    assert :ok = IMessageIntegration.handle_event(event("m-race-reset", @alice, "reset"))
    SystemsRuntime.put_env(:comma_web, :photon_test_sent, [])

    parent = SystemsRuntime.Proc.self()

    # Caller A (changed text) reserves K first and pauses inside Photon POST until caller B
    # (same text) joins K and completes with 202 accepted; then A receives IDEMPOTENCY_KEY_REUSED.
    SystemsRuntime.put_env(:comma_web, :photon_test_send_response, fn body, _keys ->
      case get_in(body, ["content", "text"]) do
        "changed" ->
          SystemsRuntime.Proc.send(parent, {:caller_a_in_flight, SystemsRuntime.Proc.self()})

          receive do
            :release_a -> {422, %{"code" => "IDEMPOTENCY_KEY_REUSED"}}
          end

        "orig" ->
          nil
      end
    end)

    task_a =
      SystemsRuntime.Task.async(fn ->
        imessage_call(agent, connect_id, "imessage.send_message", %{
          "text" => "changed",
          "resend_token" => token
        })
      end)

    handler_a =
      receive do
        {:caller_a_in_flight, pid} -> pid
      end

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "orig",
               "resend_token" => token
             })

    SystemsRuntime.Proc.send(handler_a, :release_a)

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             SystemsRuntime.Task.await(task_a, :infinity)
  end

  test "post-upload revalidation blocks dispatch on mid-upload pause or cap fill and reacquires after reset",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)
    now = SystemsClock.utc_now()
    parent = SystemsRuntime.Proc.self()

    arm_upload_barrier = fn ->
      SystemsRuntime.put_env(:comma_web, :photon_test_on_upload, fn ->
        SystemsRuntime.Proc.send(parent, {:upload_barrier, SystemsRuntime.Proc.self()})

        receive do
          :continue_upload -> :ok
        end
      end)
    end

    # 1) Space pauses mid-upload -> upload completes, but message POST is blocked with imessage_delivery_paused.
    assert :ok = IMessageIntegration.handle_event(event("m-up-pause-init", @alice, "init"))
    now_ms = SystemsClock.system_time(:millisecond)
    arm_upload_barrier.()

    task1 =
      SystemsRuntime.Task.async(fn ->
        imessage_call(agent, connect_id, "imessage.send_image", %{"path" => "/result.png"})
      end)

    uploader1 =
      receive do
        {:upload_barrier, pid} -> pid
      end

    for i <- 1..3 do
      PhotonDeliveryGuard.record_failure(%{
        message_id: "mid-upload-502-#{i}",
        space_id: @space,
        content_type: "text",
        failure_code: "MESSAGE_DELIVERY_FAILED",
        failure_status: 502,
        created_at_ms: now_ms + 1_000
      })
    end

    SystemsRuntime.Proc.send(uploader1, :continue_upload)

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             SystemsRuntime.Task.await(task1, :infinity)

    assert_received {:photon, "POST", "/attachments", _, _}
    refute_received {:photon, "POST", "/messages", _, _}

    # 2) Inbound reset + another text fills 1/1 cap mid-upload -> image POST is blocked with imessage_outbound_rate_limited.
    t2 = DateTime.add(now, 10, :second)

    {:ok, reset_ev1} =
      PhotonIMessage.to_event(
        received(
          "m-up-r1",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "ok"},
          DateTime.to_iso8601(t2)
        )
      )

    assert :ok = IMessageIntegration.handle_event(reset_ev1)

    t3 = DateTime.add(now, 20, :second)

    {:ok, reset_ev2} =
      PhotonIMessage.to_event(
        received(
          "m-up-r2",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "hi"},
          DateTime.to_iso8601(t3)
        )
      )

    arm_upload_barrier.()

    task2 =
      SystemsRuntime.Task.async(fn ->
        imessage_call(agent, connect_id, "imessage.send_image", %{"path" => "/result.png"})
      end)

    uploader2 =
      receive do
        {:upload_barrier, pid} -> pid
      end

    assert :ok = IMessageIntegration.handle_event(reset_ev2)

    assert {:ok, _} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "took slot"})

    SystemsRuntime.Proc.send(uploader2, :continue_upload)

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             SystemsRuntime.Task.await(task2, :infinity)

    assert_received {:photon, "POST", "/attachments", _, _}
    # Only the text message posted; zero attachment POST /messages.
    posts = drain_sends() |> Enum.map(&Jason.decode!/1)
    assert [%{"content" => %{"type" => "text", "text" => "took slot"}}] = posts

    # 3) Inbound reset mid-upload with open cap -> image reacquires 1 slot and preserves 1 charge.
    t4 = DateTime.add(now, 30, :second)

    {:ok, reset_ev3} =
      PhotonIMessage.to_event(
        received(
          "m-up-r3",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "go"},
          DateTime.to_iso8601(t4)
        )
      )

    assert :ok = IMessageIntegration.handle_event(reset_ev3)

    t5 = DateTime.add(now, 40, :second)

    {:ok, reset_ev4} =
      PhotonIMessage.to_event(
        received(
          "m-up-r4",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "go2"},
          DateTime.to_iso8601(t5)
        )
      )

    arm_upload_barrier.()

    task3 =
      SystemsRuntime.Task.async(fn ->
        imessage_call(agent, connect_id, "imessage.send_image", %{"path" => "/result.png"})
      end)

    uploader3 =
      receive do
        {:upload_barrier, pid} -> pid
      end

    assert :ok = IMessageIntegration.handle_event(reset_ev4)
    SystemsRuntime.Proc.send(uploader3, :continue_upload)

    assert {:ok, %{"message_id" => "pho_msg_sent"}} = SystemsRuntime.Task.await(task3, :infinity)
    assert_received {:photon, "POST", "/attachments", _, _}
    assert_received {:photon, "POST", "/messages", _, _}

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "over cap"})
  end

  test "replaying the last message of a burst does not reset the guard while a distinct equal-timestamp message does",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)

    t0 = DateTime.add(SystemsClock.utc_now(), 10, :second)
    t1 = DateTime.add(t0, 1, :second)

    {:ok, ev_a} =
      PhotonIMessage.to_event(
        received(
          "m-burst-a",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "part 1"},
          DateTime.to_iso8601(t0)
        )
      )

    {:ok, ev_b} =
      PhotonIMessage.to_event(
        received(
          "m-burst-b",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "part 2"},
          DateTime.to_iso8601(t1)
        )
      )

    merged = IMessagePhotonRuntime.merge([{"m-burst-a", t0, ev_a}, {"m-burst-b", t1, ev_b}])
    assert :ok = IMessageIntegration.handle_event(merged)

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "first"})

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "second"})

    # Replaying the last message of the burst alone (same timestamp t1) must NOT reset the cap.
    assert :ok = IMessageIntegration.handle_event(ev_b)

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "still capped"})

    # A brand-new message with the exact same timestamp t1 DOES reset the cap.
    {:ok, ev_c} =
      PhotonIMessage.to_event(
        received(
          "m-burst-c",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "new msg"},
          DateTime.to_iso8601(t1)
        )
      )

    assert :ok = IMessageIntegration.handle_event(ev_c)

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "resumed"})
  end

  test "65-message burst and tied latest-millisecond replays cannot clear pause or cap while a new equal-timestamp ID does",
       %{workspace: workspace, user: user} do
    agent = bind(workspace, user)
    %{connect_id: connect_id} = IMessageLinks.get_link(workspace["id"])
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 1)

    base = DateTime.add(SystemsClock.utc_now(), 10, :second)

    # Messages 1..63 advance by 100ms; messages 64 and 65 tie at the latest millisecond.
    burst_items =
      for i <- 1..65 do
        offset_ms = if i >= 64, do: 6_400, else: i * 100
        ts = DateTime.add(base, offset_ms, :millisecond)
        id = "m-burst65-#{i}"

        {:ok, ev} =
          PhotonIMessage.to_event(
            received(
              id,
              @alice,
              %{"type" => "text", "format" => "plain", "text" => "line #{i}"},
              DateTime.to_iso8601(ts)
            )
          )

        {id, ts, ev}
      end

    merged = IMessagePhotonRuntime.merge(burst_items)
    assert merged["message"]["latest_source_message_ids"] == ["m-burst65-64", "m-burst65-65"]
    assert :ok = IMessageIntegration.handle_event(merged)

    {_, t_last, ev_64} = Enum.at(burst_items, 63)
    {_, _, ev_65} = Enum.at(burst_items, 64)

    # Fill 1/1 cap, then replay #64 and #65 alone: neither may reset the cap.
    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "capped-1"})

    assert :ok = IMessageIntegration.handle_event(ev_64)
    assert :ok = IMessageIntegration.handle_event(ev_65)

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "blocked-cap"})

    # Also open Tier 1 pause; replaying #65 alone must NOT clear the pause either.
    t_last_ms = DateTime.to_unix(t_last, :millisecond)

    for i <- 1..3 do
      PhotonDeliveryGuard.record_failure(%{
        message_id: "b65-fail-#{i}",
        space_id: @space,
        content_type: "text",
        failure_code: "MESSAGE_DELIVERY_FAILED",
        failure_status: 502,
        created_at_ms: t_last_ms + i
      })
    end

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "blocked-pause"
             })

    assert :ok = IMessageIntegration.handle_event(ev_65)

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{
               "text" => "still-paused"
             })

    # A brand-new message #66 at the exact same latest millisecond t_last DOES clear both guards.
    {:ok, ev_66} =
      PhotonIMessage.to_event(
        received(
          "m-burst65-66",
          @alice,
          %{"type" => "text", "format" => "plain", "text" => "fresh at same ms"},
          DateTime.to_iso8601(t_last)
        )
      )

    assert :ok = IMessageIntegration.handle_event(ev_66)

    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             imessage_call(agent, connect_id, "imessage.send_message", %{"text" => "unblocked"})
  end

  defp bind(workspace, user) do
    {:ok, attempt} =
      IMessageIntegration.start_connect(user, %{}, workspace["id"], %{"handle" => @alice})

    assert :ok = IMessageIntegration.handle_event(event("m-code", @alice, attempt["code"]))
    flush_requests()
    workspace["router_agent_id"]
  end

  defp imessage_call(agent, connect_id, api, params) do
    SalixIM.Provider.call_api(agent, "imessage", api, %{
      "connect_id" => connect_id,
      "params" => Map.put(params, "chat_id", @space)
    })
  end

  test "message.accepted logs SMS downgrade warning only on direct non-auxiliary sends and message.delivered logs info without waking receiver" do
    now = DateTime.to_unix(SystemsClock.utc_now())
    test_pid = SystemsRuntime.Proc.self()
    handler_id = :"photon_acc_del_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok = :logger.add_handler(handler_id, __MODULE__.LogCollector, %{parent: test_pid})
    on_exit(fn -> :logger.remove_handler(handler_id) end)

    direct_sms =
      Jason.encode!(%{
        "type" => "message.accepted",
        "data" => %{
          "object" => %{
            "id" => "pho_msg_acc_sms",
            "platform" => "imessage",
            "status" => "accepted",
            "createdAt" => DateTime.to_iso8601(SystemsClock.utc_now()),
            "space" => %{"id" => @space, "kind" => "direct"},
            "content" => %{"type" => "text", "text" => "secret proactive body"},
            "metadata" => %{"transport" => "sms"},
            "acceptance" => %{"code" => "SMS_FALLBACK", "message" => "Downgraded to SMS"}
          }
        }
      })

    assert {:accepted, %{message_id: "pho_msg_acc_sms", message_transport: "sms"}} =
             PhotonIMessage.webhook_event(direct_sms)

    assert webhook(direct_sms, now, sign(direct_sms, now)).status == 200
    assert_received {:log_event, :warning, "imessage_photon_sms_downgrade", sms_meta}
    assert sms_meta[:message_id] == "pho_msg_acc_sms"
    assert sms_meta[:space_id] == @space
    assert sms_meta[:message_transport] == "sms"
    assert sms_meta[:acceptance_code] == "SMS_FALLBACK"
    assert is_nil(sms_meta[:acceptance_message])
    refute inspect(sms_meta) =~ "Downgraded to SMS"
    refute inspect(sms_meta) =~ "secret proactive body"

    group_sms =
      Jason.encode!(%{
        "type" => "message.accepted",
        "data" => %{
          "object" => %{
            "id" => "pho_msg_acc_grp_sms",
            "platform" => "imessage",
            "status" => "accepted",
            "space" => %{"id" => @space, "kind" => "group"},
            "content" => %{"type" => "text", "text" => "group body"},
            "metadata" => %{"transport" => "sms"}
          }
        }
      })

    assert webhook(group_sms, now, sign(group_sms, now)).status == 200
    assert_received {:log_event, :info, "imessage_photon_message_accepted_outcome", grp_meta}
    assert grp_meta[:message_id] == "pho_msg_acc_grp_sms"
    assert grp_meta[:space_kind] == "group"
    refute_received {:log_event, :warning, "imessage_photon_sms_downgrade", _}

    delivered =
      Jason.encode!(%{
        "type" => "message.delivered",
        "data" => %{
          "object" => %{
            "id" => "pho_msg_del_1",
            "platform" => "imessage",
            "status" => "delivered",
            "createdAt" => DateTime.to_iso8601(SystemsClock.utc_now()),
            "space" => %{"id" => @space, "kind" => "direct"},
            "content" => %{"type" => "text", "text" => "private delivered body"},
            "metadata" => %{"transport" => "imessage"}
          }
        }
      })

    assert {:delivered, %{message_id: "pho_msg_del_1", message_transport: "imessage"}} =
             PhotonIMessage.webhook_event(delivered)

    assert webhook(delivered, now, sign(delivered, now)).status == 200
    assert_received {:log_event, :info, "imessage_photon_message_delivered", del_meta}
    assert del_meta[:message_id] == "pho_msg_del_1"
    assert del_meta[:space_id] == @space
    assert del_meta[:message_transport] == "imessage"
    refute inspect(del_meta) =~ "private delivered body"
    settle_refute_receive({:photon_list, _})
  end

  test "ProactiveDelivery suppresses non-NANP Photon target after 3 SMS downgrades, probes after 6h, recovers on inbound/delivered, and never blocks interactive reply",
       %{workspace: workspace, session: session, user: user} do
    intl_handle = "+8613800138000"
    path = path(workspace)
    attempt = api(session, :post, path <> "/connect", %{"handle" => intl_handle}) |> json(201)
    assert :ok = IMessageIntegration.handle_event(event("m-bind", intl_handle, attempt["code"]))
    flush_requests()

    test_pid = SystemsRuntime.Proc.self()
    handler_id = :"photon_proactive_sup_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    :ok = :logger.add_handler(handler_id, __MODULE__.LogCollector, %{parent: test_pid})
    on_exit(fn -> :logger.remove_handler(handler_id) end)

    t0 = SystemsClock.utc_now()

    sms_out = fn id, mins_ago ->
      %{
        "id" => id,
        "status" => "accepted",
        "createdAt" => DateTime.to_iso8601(DateTime.add(t0, -mins_ago * 60, :second)),
        "sentBy" => %{"id" => @agent_user},
        "content" => %{"type" => "text", "text" => "reminder"},
        "metadata" => %{"transport" => "sms"}
      }
    end

    # 3 consecutive accepted/sms -> suppressed (ready: false) with safe metadata log
    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      sms_out.("out-3", 5),
      sms_out.("out-2", 20),
      sms_out.("out-1", 40)
    ])

    assert [%{"provider" => "imessage", "ready" => false, "connect_id" => connect_id}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    assert_received {:log_event, :warning, "imessage_proactive_target_suppressed", sup_meta}
    assert sup_meta[:connect_id] == connect_id
    assert sup_meta[:space_id] == @space
    assert sup_meta[:reason] == :sms_downgrade
    assert sup_meta[:bad_count] == 3
    assert sup_meta[:first_bad_message_id] == "out-1"
    refute inspect(sup_meta) =~ intl_handle

    # Interactive reply is NEVER blocked even while proactive target is ready: false.
    assert {:ok, %{"message_id" => "pho_msg_sent"}} =
             SalixIM.Provider.call_api(
               workspace["router_agent_id"],
               "imessage",
               "imessage.send_message",
               %{"connect_id" => connect_id, "params" => %{"chat_id" => @space, "text" => "Hi"}}
             )

    # Non-NANP vs +1, interleaved delivered, accepted/imessage, and dispatched do NOT false-positive.
    assert :ok = PhotonIMessage.delivery_state(@space, @agent_user, "+15550100")

    delivered_imsg = %{
      "id" => "out-del",
      "status" => "delivered",
      "createdAt" => DateTime.to_iso8601(DateTime.add(t0, -10 * 60, :second)),
      "sentBy" => %{"id" => @agent_user},
      "content" => %{"type" => "text", "text" => "ok"},
      "metadata" => %{"transport" => "imessage"}
    }

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      sms_out.("out-a", 1),
      sms_out.("out-b", 2),
      delivered_imsg,
      sms_out.("out-c", 30)
    ])

    assert [%{"provider" => "imessage", "ready" => true}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      put_in(sms_out.("out-imsg", 1), ["metadata", "transport"], "imessage"),
      Map.put(sms_out.("out-disp", 2), "status", "dispatched"),
      put_in(sms_out.("out-imsg-2", 3), ["metadata", "transport"], "imessage")
    ])

    assert [%{"provider" => "imessage", "ready" => true}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    # Immediate recovery on non-SMS inbound or delivered(imessage) at top of list.
    inbound_imsg = %{
      "id" => "in-1",
      "status" => "received",
      "createdAt" => DateTime.to_iso8601(t0),
      "sentBy" => %{"id" => "pho_usr_other"},
      "content" => %{"type" => "text", "text" => "back online"},
      "metadata" => %{"transport" => "imessage"}
    }

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      inbound_imsg,
      sms_out.("out-3", 5),
      sms_out.("out-2", 20),
      sms_out.("out-1", 40)
    ])

    assert [%{"provider" => "imessage", "ready" => true}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      delivered_imsg,
      sms_out.("out-3", 5),
      sms_out.("out-2", 20),
      sms_out.("out-1", 40)
    ])

    assert [%{"provider" => "imessage", "ready" => true}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      put_in(delivered_imsg, ["metadata", "transport"], "sms"),
      sms_out.("out-3", 5),
      sms_out.("out-2", 20),
      sms_out.("out-1", 40)
    ])

    assert [%{"provider" => "imessage", "ready" => true}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    # 3 consecutive 502 MESSAGE_DELIVERY_FAILED suppress both +86 and +1.
    failed_502 = fn id, mins_ago ->
      %{
        "id" => id,
        "status" => "failed",
        "createdAt" => DateTime.to_iso8601(DateTime.add(t0, -mins_ago * 60, :second)),
        "sentBy" => %{"id" => @agent_user},
        "content" => %{"type" => "text", "text" => "reminder"},
        "failure" => %{"status" => 502, "code" => "MESSAGE_DELIVERY_FAILED"}
      }
    end

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      failed_502.("fail-3", 0),
      failed_502.("fail-2", 10),
      failed_502.("fail-1", 20)
    ])

    assert [%{"provider" => "imessage", "ready" => false}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    assert {:undelivered, %{reason: :failed, count: 3, first_bad_message_id: "fail-1"}} =
             PhotonIMessage.delivery_state(@space, @agent_user, "+15550100")

    # Missing or invalid createdAt fails open to :ok.
    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      Map.delete(failed_502.("fail-no-ts-3", 0), "createdAt"),
      Map.put(failed_502.("fail-bad-ts-2", 10), "createdAt", "not-a-timestamp"),
      Map.put(failed_502.("fail-nil-ts-1", 20), "createdAt", nil)
    ])

    assert :ok = PhotonIMessage.delivery_state(@space, @agent_user, intl_handle)

    # Exact 6h boundary: 6h - 1ms is still suppressed; +1ms (6h) opens the probe.
    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      failed_502.("fail-b-3", 0),
      failed_502.("fail-b-2", 10),
      failed_502.("fail-b-1", 20)
    ])

    SystemsClock.advance(6 * 60 * 60 * 1_000 - 1)

    assert {:undelivered, %{reason: :failed, count: 3}} =
             PhotonIMessage.delivery_state(@space, @agent_user, intl_handle)

    SystemsClock.advance(1)
    assert :ok = PhotonIMessage.delivery_state(@space, @agent_user, intl_handle)

    # Fail-open on Photon 500 or timeout.
    t_now = SystemsClock.utc_now()

    sms_now = fn id, mins_ago ->
      %{
        "id" => id,
        "status" => "accepted",
        "createdAt" => DateTime.to_iso8601(DateTime.add(t_now, -mins_ago * 60, :second)),
        "sentBy" => %{"id" => @agent_user},
        "content" => %{"type" => "text", "text" => "reminder"},
        "metadata" => %{"transport" => "sms"}
      }
    end

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      sms_now.("out-3", 5),
      sms_now.("out-2", 20),
      sms_now.("out-1", 40)
    ])

    SystemsRuntime.put_env(:comma_web, :photon_test_list_status, 500)

    assert [%{"provider" => "imessage", "ready" => true}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    SystemsRuntime.put_env(:comma_web, :photon_test_list_status, 200)
    SystemsRuntime.put_env(:comma_web, :photon_test_list_delay_ms, 500)

    assert :ok =
             PhotonIMessage.delivery_state(@space, @agent_user, intl_handle, timeout_ms: 50)

    SystemsRuntime.delete_env(:comma_web, :photon_test_list_delay_ms)

    # Advancing clock by 6 hours allows 1 natural self-healing probe.
    SystemsClock.advance(6 * 60 * 60 * 1_000)

    assert [%{"provider" => "imessage", "ready" => true}] =
             CommaWeb.ProactiveDelivery.personal_targets(workspace, user["id"])

    # End-to-end ProactiveUnreadFallback check: suppressed (+86, 3 SMS downgrades) sends 0 POST /messages;
    # advancing 6 hours allows 1 natural probe POST /messages.
    {:ok, workspace, _ctx, home} =
      CommaWeb.HomeMail.context(user, %{}, workspace["default_group_id"])

    group = workspace["default_group_id"]
    router = workspace["router_agent_id"]
    key = SalixIM.MailInteraction.key("slack", "imsg-sms-incident-1")

    assert {:ok, presented} =
             SalixIM.ConversationServer.mail_interaction(group, home, user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "ordinary",
               "assessment" => %{"role" => "act", "code" => false, "signal" => false},
               "key" => key,
               "request_id" => "present-imsg-sms-incident-1",
               "text" => "Reminder needing review",
               "subject" => "Reminder",
               "account_id" => "slack",
               "thread_id" => "imsg-sms-incident-1",
               "message_id" => "v1"
             })

    assert {:ok, _notified} =
             CommaWeb.HomeMail.action(user, %{}, group, %{
               "action" => "notify",
               "key" => key,
               "generation" => presented["generation"],
               "request_id" => "notify-imsg-sms-incident-1",
               "reason" => "Action needed"
             })

    assert {:ok, _reply} =
             SalixIM.ConversationServer.append_group_conversation_message(group, home, %{
               "actor_type" => "agent",
               "agent_id" => router,
               "content" => [%{"type" => "text", "text" => "Urgent reminder for you."}],
               "delivery_filter" => %{"participant_ids" => []}
             })

    t1 = SystemsClock.utc_now()

    recent_sms = fn id, mins_ago ->
      %{
        "id" => id,
        "status" => "accepted",
        "createdAt" => DateTime.to_iso8601(DateTime.add(t1, -mins_ago * 60, :second)),
        "sentBy" => %{"id" => @agent_user},
        "content" => %{"type" => "text", "text" => "reminder"},
        "metadata" => %{"transport" => "sms"}
      }
    end

    SystemsRuntime.put_env(:comma_web, :photon_test_space_messages, [
      recent_sms.("out-inc-3", 5),
      recent_sms.("out-inc-2", 20),
      recent_sms.("out-inc-1", 40)
    ])

    fallback_args = %{
      "workspace_id" => workspace["id"],
      "group_id" => group,
      "home_id" => home,
      "owner_user_id" => user["id"],
      "key" => key,
      "generation" => presented["generation"],
      "notify_request_id" => "notify-imsg-sms-incident-1",
      "after_seq" => 0
    }

    flush_requests()
    assert :ok = CommaWeb.ProactiveUnreadFallback.deliver(fallback_args)
    assert drain_sends() == []

    SystemsClock.advance(6 * 60 * 60 * 1_000)
    assert :ok = CommaWeb.ProactiveUnreadFallback.deliver(fallback_args)
    assert [probe_body] = drain_sends()
    assert Jason.decode!(probe_body)["content"]["text"] == "Urgent reminder for you."
  end

  test "SMS inbound does not reset PhotonDeliveryGuard while iMessage inbound does", %{
    workspace: workspace,
    session: session
  } do
    url =
      SystemsRuntime.get_env(:comma_core, :task_share_rate_limit_redis_url) ||
        SystemsRuntime.fetch_env!(:salix_web, :site_rate_limit_redis_url)

    redis = start_supervised!({Redix, {url, [sync_connect: true]}}, id: :imsg_sms_guard_redis)
    prev_redis = SystemsRuntime.get_env(:salix_im, :photon_delivery_guard_redis)
    SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, redis)

    on_exit(fn ->
      PhotonDeliveryGuard.reset(@space, redis: redis)

      if is_nil(prev_redis),
        do: SystemsRuntime.delete_env(:salix_im, :photon_delivery_guard_redis),
        else: SystemsRuntime.put_env(:salix_im, :photon_delivery_guard_redis, prev_redis)
    end)

    path = path(workspace)
    attempt = api(session, :post, path <> "/connect", %{"handle" => @alice}) |> json(201)
    assert :ok = IMessageIntegration.handle_event(event("m-bind-guard", @alice, attempt["code"]))
    PhotonDeliveryGuard.reset(@space)

    # SMS inbound clears unanswered outbound rate limit (so active SMS users are never stuck).
    SystemsRuntime.put_env(:salix_im, :imessage_photon_guard, unanswered_limit: 3)

    for i <- 1..3 do
      assert {:ok, {:admitted, _, _}} = PhotonDeliveryGuard.admit_send(@space, "unans-#{i}")
    end

    assert {:error, %{"code" => "imessage_outbound_rate_limited"}} =
             PhotonDeliveryGuard.admit_send(@space, "unans-4")

    at_rl = DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 2, :second))

    {:ok, sms_rl_ev} =
      received(
        "m-sms-rl",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "reply via sms"},
        at_rl
      )
      |> Map.put("metadata", %{"transport" => "sms"})
      |> PhotonIMessage.to_event()

    assert :ok = IMessageIntegration.handle_event(sms_rl_ev)

    assert {:ok, {:admitted, "unans-after-sms", _}} =
             PhotonDeliveryGuard.admit_send(@space, "unans-after-sms")

    now_ms = SystemsClock.system_time(:millisecond)

    for i <- 1..3 do
      PhotonDeliveryGuard.record_failure(%{
        space_id: @space,
        message_id: "fail-#{i}",
        content_type: "text",
        failure_status: 502,
        failure_code: "MESSAGE_DELIVERY_FAILED",
        created_at_ms: now_ms
      })
    end

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             PhotonDeliveryGuard.check_send(@space)

    at = DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 5, :second))

    {:ok, sms_ev} =
      received("m-sms-in", @alice, %{"type" => "text", "format" => "plain", "text" => "sms"}, at)
      |> Map.put("metadata", %{"transport" => "sms"})
      |> PhotonIMessage.to_event()

    assert :ok = IMessageIntegration.handle_event(sms_ev)

    assert {:error, %{"code" => "imessage_delivery_paused"}} =
             PhotonDeliveryGuard.check_send(@space)

    {:ok, imsg_ev} =
      received(
        "m-imsg-in",
        @alice,
        %{"type" => "text", "format" => "plain", "text" => "imsg"},
        at
      )
      |> Map.put("metadata", %{"transport" => "imessage"})
      |> PhotonIMessage.to_event()

    assert :ok = IMessageIntegration.handle_event(imsg_ev)
    assert :ok = PhotonDeliveryGuard.check_send(@space)
  end

  test "dedicated_line skips unavailable lines, prefers available, and stays compatible without imessageHealth" do
    SystemsRuntime.put_env(:comma_web, :photon_test_mode, "dedicated")

    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [
      %{
        "detail" => %{
          "phoneNumber" => "+15550001111",
          "imessageHealth" => %{"overallStatus" => "unavailable"}
        }
      },
      %{
        "detail" => %{
          "phoneNumber" => "+15550002222",
          "imessageHealth" => %{"overallStatus" => "degraded"}
        }
      },
      %{
        "detail" => %{
          "phoneNumber" => "+15550003333",
          "imessageHealth" => %{"overallStatus" => "available"}
        }
      }
    ])

    assert {:ok, %{"line_handle" => "+15550003333"}} =
             PhotonIMessage.dedicated_line_for("ws-health-1")

    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [
      %{
        "detail" => %{
          "phoneNumber" => "+15550001111",
          "imessageHealth" => %{"overallStatus" => "unavailable"}
        }
      },
      %{
        "detail" => %{"phoneNumber" => "+15550004444"}
      }
    ])

    assert {:ok, %{"line_handle" => "+15550004444"}} =
             PhotonIMessage.dedicated_line_for("ws-health-2")

    SystemsRuntime.put_env(:comma_web, :photon_test_resources, [
      %{
        "detail" => %{
          "phoneNumber" => "+15550001111",
          "imessageHealth" => %{"overallStatus" => "unavailable"}
        }
      }
    ])

    assert {:error, :imessage_capacity_reached} =
             PhotonIMessage.dedicated_line_for("ws-health-3")
  end

  defp flush_requests do
    receive do
      {:photon, _, _, _, _} -> flush_requests()
    after
      0 -> :ok
    end
  end

  defp drain_sends(acc \\ []) do
    receive do
      {:photon, "POST", "/messages", body, _} -> drain_sends([body | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp event(id, handle, text) do
    {:ok, event} =
      PhotonIMessage.to_event(
        received(id, handle, %{"type" => "text", "format" => "plain", "text" => text}, nil)
      )

    event
  end

  defp received(id, handle, content, created_at) do
    user_id = if handle == @alice, do: @alice_user, else: "pho_usr_00000000000000000000000other"

    %{
      "id" => id,
      "status" => "received",
      "platform" => "imessage",
      "createdAt" => created_at,
      "sentBy" => %{"id" => user_id, "handle" => handle, "kind" => "human"},
      "receivedBy" => %{"id" => @agent_user, "handle" => @line, "kind" => "agent"},
      "space" => %{"id" => @space, "kind" => "direct", "participantIds" => [@agent_user, user_id]},
      "content" => content
    }
  end

  defp sign(body, timestamp, secret \\ @webhook_secret) do
    key = secret |> String.replace_prefix("whsec_", "") |> Base.decode64!()

    "v1," <>
      Base.encode64(:crypto.mac(:hmac, :sha256, key, "#{@webhook_id}.#{timestamp}." <> body))
  end

  defp webhook(body, timestamp, signature, id \\ @webhook_id) do
    conn(:post, "/v1/comma/integrations/imessage/photon/webhook", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("webhook-id", id)
    |> put_req_header("webhook-timestamp", Integer.to_string(timestamp))
    |> put_req_header("webhook-signature", signature)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp path(workspace), do: "/v1/comma/workspaces/#{workspace["id"]}/integrations/imessage"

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

  defmodule LogCollector do
    def log(%{level: level, msg: msg, meta: meta}, %{parent: parent}) do
      text =
        case msg do
          {:string, chardata} -> IO.iodata_to_binary(chardata)
          {:report, report} -> inspect(report)
          {format, args} -> :io_lib.format(format, args) |> IO.iodata_to_binary()
        end

      if text in [
           "imessage_photon_message_accepted",
           "imessage_photon_webhook_ignored",
           "imessage_photon_sms_downgrade",
           "imessage_photon_message_accepted_outcome",
           "imessage_photon_message_delivered",
           "imessage_proactive_target_suppressed"
         ] do
        SystemsRuntime.Proc.send(parent, {:log_event, level, text, meta})
      end

      :ok
    end
  end
end
