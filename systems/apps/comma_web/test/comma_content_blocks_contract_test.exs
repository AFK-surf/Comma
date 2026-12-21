defmodule CommaWeb.CommaMessageResourceTest do
  use Comma.DataCase, async: false
  import ExUnit.CaptureLog
  require SystemsRuntime.Proc

  @admin_token "test-token"

  test "dynamic UI bytes survive history reload and reject another workspace reader" do
    %{workspace: workspace, session: session} =
      create_workspace_session("dynamic-ui@example.com", "Dynamic UI")

    conversation = create_conversation(session, workspace)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"]
      })

    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: workspace["billing_account_id"],
               credits: 100,
               valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
               expires_at: DateTime.add(SystemsClock.utc_now(), 1, :day),
               source_type: "manual_contract",
               source_id: "ui-test",
               source_event_id: workspace["id"],
               idempotency_key: workspace["id"]
             })

    agent_id = workspace["router_agent_id"]
    group_id = workspace["default_group_id"]
    worker_id = workspace["default_worker_agent_id"]

    # A bars card needs runtime level 2, so the block and the payload carry version 2.
    assert {:ok, %{"version" => 2} = payload} =
             SalixAgent.Tools.DynamicUI.validate(%{
               "html" => "<section id='sources'></section>",
               "script" => "comma.card('sources', 'bars', comma.data.sources);",
               "data" => %{
                 "sources" => %{
                   "title" => "Sources",
                   "items" => [%{"label" => "Direct", "value" => 128}]
                 }
               },
               "summary" => "Direct: 128 visitors"
             })

    bytes = Jason.encode!(payload)
    {result, events} = SalixAgent.Tools.DynamicUI.create(payload, %{agent_id: worker_id})
    block = Jason.decode!(result)["content"]
    ui_ref = block["ui_ref"]
    path = block["path"]

    assert {:ok, _} =
             SalixAgent.AgentWorkspace.seed_operation(worker_id, "ui-create-test", %{}, events)

    assert {:ok, worker_content} =
             SalixIM.ConversationAttachments.bind_sender_files(worker_id, [block])

    assert {:ok, [projected]} =
             SalixIM.ConversationAttachments.materialize_messages(agent_id, [
               %{
                 "actor_type" => "agent",
                 "agent_id" => worker_id,
                 "message_id" => SalixStore.Ids.new_message_id(),
                 "content" => worker_content
               }
             ])

    assert {:ok, content} =
             SalixIM.ConversationAttachments.bind_sender_files(agent_id, projected["content"])

    assert hd(content)["blob_ref"] == hd(worker_content)["blob_ref"]

    assert {:ok, %{"message_id" => message_id}} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["id"],
               agent_id,
               %{"client_request_id" => "dynamic-ui-1", "content" => content}
             )

    seed_agent_vfs!(worker_id, %{path => "later source change"})
    assert {:error, _} = SalixIM.ConversationAttachments.bind_sender_files(worker_id, [block])
    url = "/v1/comma/groups/#{group_id}/conversations/#{conversation["id"]}"
    detail = user_req(session["token"], :get, url) |> expect_status(200)
    message = Enum.find(detail.body["messages"], &(&1["message_id"] == message_id))

    assert [
             %{
               "type" => "dynamic_ui",
               "ui_ref" => ^ui_ref,
               "blob_ref" => ref,
               "version" => 2,
               "title" => "Sources"
             }
           ] =
             message["content"]

    assert ref["uuid"] == hd(content)["blob_ref"]["uuid"]
    resource_url = url <> "/messages/#{message_id}/attachments/0"

    assert (user_req(session["token"], :get, resource_url, decode_body: false)
            |> expect_status(200)).body == bytes

    user_req(session["token"], :post, url <> "/messages",
      json: %{
        "message" => %{"type" => "text", "text" => "Refresh this card"},
        "client_request_id" => "ui-followup",
        "reply_to_message_id" => message_id
      }
    )
    |> expect_status(202)

    updated = user_req(session["token"], :get, url) |> expect_status(200)

    assert Enum.any?(
             updated.body["messages"],
             &(&1["actor_type"] == "user" and &1["reply_to_message_id"] == message_id)
           )

    %{session: outsider} = create_workspace_session("dynamic-ui-outsider@example.com", "Other")
    assert user_req(outsider["token"], :get, resource_url).status in [403, 404]
  end

  test "router-created declarative dynamic_ui binds blob_ref, survives history reload, and rejects outsiders" do
    %{workspace: workspace, session: session} =
      create_workspace_session("router-dynamic-ui@example.com", "Router Dynamic UI")

    grant_credits!(workspace)
    conversation = create_conversation(session, workspace)
    router_id = workspace["router_agent_id"]
    group_id = workspace["default_group_id"]
    example = SalixAgent.Tools.DynamicUI.example_params()

    assert {:ok, %{"version" => 4} = payload} =
             SalixAgent.Tools.DynamicUI.validate(example, declarative_only: true)

    bytes = Jason.encode!(payload)

    {result, events} =
      SalixAgent.Tools.DynamicUI.create(example, %{agent_id: router_id, role: "router"})

    block = Jason.decode!(result)["content"]
    ui_ref = block["ui_ref"]
    assert block["type"] == "dynamic_ui"
    assert block["origin_task_id"] == nil
    assert block["version"] == 4

    assert {:ok, _} =
             SalixAgent.AgentWorkspace.seed_operation(
               router_id,
               "router-ui-create-test",
               %{},
               events
             )

    assert {:ok, [bound] = content} =
             SalixIM.ConversationAttachments.bind_sender_files(router_id, [block])

    assert bound["ui_ref"] == ui_ref
    assert bound["origin_task_id"] == nil
    assert %{"kind" => "blob", "uuid" => uuid} = bound["blob_ref"]
    assert is_binary(uuid) and uuid != ""

    assert {:ok, %{"message_id" => message_id}} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["id"],
               router_id,
               %{"client_request_id" => "router-dynamic-ui-1", "content" => content}
             )

    url = "/v1/comma/groups/#{group_id}/conversations/#{conversation["id"]}"
    detail = user_req(session["token"], :get, url) |> expect_status(200)
    message = Enum.find(detail.body["messages"], &(&1["message_id"] == message_id))

    assert [
             %{
               "type" => "dynamic_ui",
               "ui_ref" => ^ui_ref,
               "blob_ref" => %{"uuid" => ^uuid},
               "version" => 4,
               "origin_task_id" => nil
             }
           ] = message["content"]

    resource_url = url <> "/messages/#{message_id}/attachments/0"

    assert (user_req(session["token"], :get, resource_url, decode_body: false)
            |> expect_status(200)).body == bytes

    %{session: outsider} = create_workspace_session("router-ui-outsider@example.com", "Other")
    assert user_req(outsider["token"], :get, resource_url).status in [403, 404]
  end

  test "a question card sent by the Agent is answered once, only with its own choices" do
    %{workspace: workspace, session: session} =
      create_workspace_session("question-card@example.com", "Question Card")

    grant_credits!(workspace)
    conversation = create_conversation(session, workspace)
    group_id = workspace["default_group_id"]
    conversation_id = conversation["id"]
    agent_id = workspace["router_agent_id"]
    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    assert {:ok, %{"message_id" => question_id}} =
             Salix.Bindings.AgentIMProvider.call_api(
               agent_id,
               "internal",
               "internal.send_message",
               %{
                 "connect_id" => "internal",
                 "tool_call_id" => "question-card-1",
                 "params" => %{
                   "conversation_id" => conversation_id,
                   "request_id" => "question-card-1",
                   "delivery_filter" => %{"participant_ids" => []},
                   "content" => [
                     %{"type" => "text", "text" => "下周三两个会撞了。"},
                     %{
                       "type" => "question",
                       "prompt" => "这两个会怎么处理？",
                       "choices" => [
                         %{"label" => "把同步会挪到周四", "recommended" => true},
                         %{"label" => "两个都参加"}
                       ]
                     }
                   ]
                 },
                 "tool_context" => %{"runtime_kind" => "internal", "session_id" => session_id}
               }
             )

    url = "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}"
    detail = user_req(session["token"], :get, url) |> expect_status(200)
    question_message = Enum.find(detail.body["messages"], &(&1["message_id"] == question_id))

    assert [
             %{"type" => "text"},
             %{"type" => "question", "choices" => [%{"id" => "c1"}, %{"id" => "c2"}]},
             %{"type" => "text", "fallback_for" => "question"}
           ] = question_message["content"]

    answer = fn choice_ids, request_id ->
      user_req(session["token"], :post, url <> "/messages",
        json: %{
          "message" => %{
            "content" => [
              %{"type" => "text", "text" => "选了。"},
              %{
                "type" => "question_answer",
                "question_message_id" => question_id,
                "choice_ids" => choice_ids
              }
            ]
          },
          "client_request_id" => request_id,
          "reply_to_message_id" => question_id
        }
      )
    end

    refused = answer.(["c9"], "question-answer:refused")
    assert refused.status in 400..422, inspect(refused.body)

    answer.(["c1"], "question-answer:" <> question_id) |> expect_status(202)

    {other_device, conflict_log} =
      with_log(fn -> answer.(["c2"], "question-answer:" <> question_id) end)

    assert other_device.status == 409, inspect(other_device.body)
    assert conflict_log =~ "conversation message send conflict"
    assert conflict_log =~ "group_id=#{group_id}"
    assert conflict_log =~ "conversation_id=#{conversation_id}"
    assert conflict_log =~ "question-answer:#{question_id}"
    assert conflict_log =~ "idempotency identity was already used for different content"

    updated = user_req(session["token"], :get, url) |> expect_status(200)

    assert [
             %{
               "actor_type" => "user",
               "reply_to_message_id" => ^question_id,
               "content" => [
                 %{"type" => "text", "text" => "选了。"},
                 %{"type" => "question_answer", "choice_ids" => ["c1"]}
               ]
             }
           ] = Enum.filter(updated.body["messages"], &(&1["reply_to_message_id"] == question_id))
  end

  test "a computer's own login is chosen from a conversation only on its owner's yes to the Router's card" do
    %{workspace: workspace, session: session, user: user} =
      create_workspace_session("local-account@example.com", "Local Account")

    grant_credits!(workspace)
    conversation = create_conversation(session, workspace)
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    conversation_id = conversation["id"]
    agent_id = workspace["router_agent_id"]
    url = "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}"
    test_pid = SystemsRuntime.Proc.self()

    # A computer whose desktop connection answers `account_source` and tells the test what it was asked.
    device = fn name, owner, capabilities ->
      {:ok, token} =
        SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
          "meta" => %{"owner_user_id" => owner, "surface" => "comma"}
        })

      transport = "local-account-#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      {:ok, ^transport, _record} =
        SalixEnv.Registry.connect(
          to_string(node()),
          %{
            "tenant_id" => tenant_id,
            "group_id" => group_id,
            "device_id" => token["device_id"],
            "connector_id" => token["connector_id"],
            "name" => name,
            "capabilities" => capabilities
          },
          connection_generation: 0,
          credential_generation: token["credential_generation"],
          transport_id: transport
        )

      connector =
        SystemsRuntime.Proc.spawn_link(fn ->
          SalixEnv.Bridge.register_owner(transport)
          SystemsRuntime.Proc.send(test_pid, {:connector_ready, name})

          loop = fn loop ->
            SystemsRuntime.Proc.receive do
              {:env_rpc, ref, from, %{"method" => "account_source", "params" => params}} ->
                SystemsRuntime.Proc.send(test_pid, {:account_source, name, params})

                reply = %{
                  "workspace" => "ws",
                  "runtime" => params["runtime"],
                  "source" => "local",
                  "signed_in" => true
                }

                SystemsRuntime.Proc.send(from, {:env_rpc_reply, ref, {:ok, reply}})
                loop.(loop)

              :stop ->
                :ok
            end
          end

          loop.(loop)
        end)

      on_exit(fn ->
        if SystemsRuntime.Proc.alive?(connector), do: SystemsRuntime.Proc.send(connector, :stop)
      end)

      SystemsRuntime.Proc.receive do
        {:connector_ready, ^name} -> :ok
      end

      token["device_id"]
    end

    capable = %{"tasks" => 2, "task_models" => %{"claude" => []}, "account_source" => 1}
    mac = device.("mac", user["id"], capable)
    mac_b = device.("mac-b", user["id"], capable)
    others = device.("others", "usr_other_member", capable)
    old = device.("old", user["id"], %{"tasks" => 2, "task_models" => %{"claude" => []}})
    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)
    owner_id = user["id"]

    ctx = fn message_id, call_id ->
      %{
        agent_id: agent_id,
        session_id: session_id,
        tenant_id: tenant_id,
        group_id: group_id,
        role: "router",
        runtime_kind: :internal,
        tool_call_id: call_id,
        acting:
          {:person,
           %{
             "provider" => "internal",
             "conversation_id" => conversation_id,
             "message_id" => message_id,
             "principal_ref" => %{"subject_id" => owner_id}
           }, nil}
      }
    end

    detail = fn ->
      (user_req(session["token"], :get, url) |> expect_status(200)).body["messages"]
    end

    outcome = fn
      {:tool_failure, _json, code, _class, _message, _} -> {:refused, code}
      # A delivered card carries its send's egress fact beside its content.
      {json, [%{"egress" => _}]} when is_binary(json) -> {:ok, Jason.decode!(json)}
      json when is_binary(json) -> {:ok, Jason.decode!(json)}
    end

    # The server writes the card for one computer and runtime; the Router names only them.
    ask_card = fn device_id, call_id ->
      outcome.(
        SalixAgent.Tools.DeviceConnection.ask_local_account(
          %{"device_id" => device_id, "runtime" => "claude", "locale" => "zh-CN"},
          ctx.("msg-request", call_id)
        )
      )
    end

    answer = fn question_id, choice ->
      user_req(session["token"], :post, url <> "/messages",
        json: %{
          "message" => %{
            "content" => [
              %{"type" => "text", "text" => "选了。"},
              %{
                "type" => "question_answer",
                "question_message_id" => question_id,
                "choice_ids" => [choice]
              }
            ]
          },
          "client_request_id" => "answer:" <> question_id,
          "reply_to_message_id" => question_id
        }
      )
      |> expect_status(202)

      Enum.find(detail.(), &(&1["reply_to_message_id"] == question_id))["message_id"]
    end

    choose = fn device_id, runtime, message_id ->
      outcome.(
        SalixAgent.Tools.DeviceConnection.use_local_account(
          %{"device_id" => device_id, "runtime" => runtime},
          ctx.(message_id, "choose-" <> message_id)
        )
      )
    end

    # Only for the owner's own connected computer whose station takes the request.
    assert ask_card.(others, "ask-others") == {:refused, "not_owner"}
    assert ask_card.(old, "ask-old") == {:refused, "station_outdated"}

    assert {:ok, %{"message_id" => card_id}} = ask_card.(mac, "ask-mac")
    card = Enum.find(detail.(), &(&1["message_id"] == card_id))

    assert %{
             "type" => "question",
             "prompt" => prompt,
             "choices" => [
               %{"id" => "use_local_account", "label" => "用这台电脑的登录"},
               %{"id" => "drive_remotely", "label" => "不用，远程操作这台电脑"}
             ],
             "allow_other" => false
           } = Enum.find(card["content"], &(&1["type"] == "question"))

    assert prompt =~ "mac" and prompt =~ "Claude Code"

    # No answer on this turn (the card itself): nothing asked of the computer.
    assert choose.(mac, "claude", card_id) == {:refused, "confirmation_required"}

    # A card the Router wrote itself, with the same choice id, binds nothing.
    assert {:ok, %{"message_id" => own_id}} =
             Salix.Bindings.AgentIMProvider.call_api(
               agent_id,
               "internal",
               "internal.send_message",
               %{
                 "connect_id" => "internal",
                 "tool_call_id" => "own-card",
                 "params" => %{
                   "conversation_id" => conversation_id,
                   "request_id" => "own-card",
                   "content" => [
                     %{
                       "type" => "question",
                       "prompt" => "用 mac 上已登录的 Claude Code 运行这个任务吗？",
                       "choices" => [
                         %{"id" => "use_local_account", "label" => "用这台电脑的登录"},
                         %{"id" => "drive_remotely", "label" => "不用"}
                       ]
                     }
                   ]
                 },
                 "tool_context" => %{"runtime_kind" => "internal", "session_id" => session_id}
               }
             )

    assert choose.(mac, "claude", answer.(own_id, "use_local_account")) ==
             {:refused, "confirmation_required"}

    # The owner's no.
    {:ok, %{"message_id" => no_card}} = ask_card.(mac, "ask-mac-no")

    assert choose.(mac, "claude", answer.(no_card, "drive_remotely")) ==
             {:refused, "confirmation_required"}

    # The owner's yes for mac / Claude Code allows neither another computer of theirs nor another runtime.
    yes = answer.(card_id, "use_local_account")
    assert choose.(mac_b, "claude", yes) == {:refused, "confirmation_required"}
    assert choose.(mac_b, "codex", yes) == {:refused, "confirmation_required"}
    assert choose.(mac, "codex", yes) == {:refused, "confirmation_required"}
    refute_received {:account_source, _, _}

    # Exactly what was asked: only the local sign-in, for that computer and runtime, by its owner.
    assert {:ok, %{"source" => "local", "runtime" => "claude", "signed_in" => true}} =
             choose.(mac, "claude", yes)

    assert_received {:account_source, "mac",
                     %{"runtime" => "claude", "source" => "local", "by" => ^owner_id}}

    refute_received {:account_source, _, _}
  end

  defp grant_credits!(workspace) do
    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"]
      })

    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: workspace["billing_account_id"],
               credits: 100,
               valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
               expires_at: DateTime.add(SystemsClock.utc_now(), 1, :day),
               source_type: "manual_contract",
               source_id: "question-card-test",
               source_event_id: workspace["id"],
               idempotency_key: workspace["id"]
             })
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)
    ensure_fake_s3!()
    SalixAgent.TestSupport.stop_all_agents()

    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    prev_salix_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_api_token = SystemsRuntime.get_env(:comma_web, :api_token)
    prev_heartbeat_ms = SystemsRuntime.get_env(:comma_web, :comma_sse_heartbeat_ms)
    prev_im_notifier = SystemsRuntime.get_env(:salix_im, :conversation_notifier)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_web, :api_token, @admin_token)
    SystemsRuntime.put_env(:comma_web, :comma_sse_heartbeat_ms, 50)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    CommaWeb.Application.register_im_notifier()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)
      restore_env(:salix_agent, :im_provider_mod, prev_im_provider)
      restore_env(:comma_web, :api_token, prev_api_token)
      restore_env(:comma_web, :comma_sse_heartbeat_ms, prev_heartbeat_ms)
      restore_env(:comma_core, :salix_client, prev_salix_client)
      restore_env(:salix_im, :conversation_notifier, prev_im_notifier)
    end)

    :ok
  end

  test "an Agent image reference from the canonical Message renders the immutable bytes" do
    %{workspace: workspace, session: session} =
      create_workspace_session("message-resource@example.com", "Message Resource")

    conversation = create_conversation(session, workspace)
    agent_id = workspace["router_agent_id"]
    image_path = "/artifacts/client-visible.png"
    file_path = "/artifacts/report.txt"

    png =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      )

    seed_agent_vfs!(agent_id, %{image_path => png, file_path => "report body"})

    assert {:ok, content} =
             SalixIM.ConversationAttachments.bind_sender_files(agent_id, [
               %{"type" => "text", "text" => "The artifacts are ready."},
               %{
                 "type" => "image",
                 "file_ref" => %{"environment_id" => "vfs", "path" => image_path},
                 "file_name" => "client-visible.png",
                 "mime_type" => "image/png",
                 "size" => byte_size(png)
               },
               %{
                 "type" => "file",
                 "path" => file_path,
                 "file_name" => "report.txt",
                 "mime_type" => "text/plain",
                 "size" => byte_size("report body")
               }
             ])

    assert {:ok, %{"inserted" => true, "message_id" => message_id}} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               workspace["default_group_id"],
               salix_conversation_id(conversation),
               agent_id,
               %{
                 "client_request_id" => "message-resource-1",
                 "content" => content
               }
             )

    # The canonical block's blob ref is the sent snapshot, not a later read of
    # the mutable VFS path.
    seed_agent_vfs!(agent_id, %{image_path => "changed after send"})

    body =
      user_req(
        session["token"],
        :get,
        "/v1/comma/groups/#{workspace["default_group_id"]}/conversations/#{conversation["id"]}"
      )
      |> expect_status(200)
      |> Map.fetch!(:body)

    message = Enum.find(body["messages"], &(&1["message_id"] == message_id))
    image = Enum.find(message["content"], &(&1["type"] == "image"))
    file = Enum.find(message["content"], &(&1["type"] == "file"))

    assert message["agent_id"] == agent_id
    assert image["file_ref"] == %{"environment_id" => "vfs", "path" => image_path}
    assert image["file_name"] == "client-visible.png"

    assert %{"kind" => "blob", "uuid" => uuid, "hash" => hash, "size" => size} =
             image["blob_ref"]

    assert byte_size(uuid) == 32
    assert byte_size(hash) == 64
    assert size == byte_size(png)
    assert file["file_name"] == "report.txt"
    assert file["blob_ref"]["kind"] == "blob"

    resource =
      user_req(
        session["token"],
        :post,
        "/v1/comma/groups/#{workspace["default_group_id"]}/agents/#{agent_id}/resources",
        json: %{"ref" => image["blob_ref"]}
      )
      |> expect_status(200)

    assert resource.body == png
  end

  @tag :worker_file_delivery
  test "Agent file binding rejects missing VFS paths and corrected PDF bytes download through Comma HTTP" do
    %{workspace: workspace, session: session} =
      create_workspace_session("pdf-delivery@example.com", "PDF Delivery")

    conversation = create_conversation(session, workspace)
    agent_id = workspace["router_agent_id"]
    group_id = workspace["default_group_id"]
    conversation_id = conversation["id"]
    path = "/artifacts/Apple_Report_2026.pdf"
    pdf = File.read!(Path.expand("../../salix_agent/test/fixtures/attached-report.pdf", __DIR__))
    seed_agent_vfs!(agent_id, %{path => pdf})
    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    base = %{
      "type" => "file",
      "file_name" => "Apple_Report_2026.pdf",
      "mime_type" => "application/pdf"
    }

    forged_ref = %{
      "kind" => "blob",
      "uuid" => String.duplicate("a", 32),
      "hash" => String.duplicate("b", 64),
      "size" => 1
    }

    send_file = fn block, request_id ->
      Salix.Bindings.AgentIMProvider.call_api(agent_id, "internal", "internal.send_message", %{
        "connect_id" => "internal",
        "tool_call_id" => request_id,
        "params" => %{
          "conversation_id" => conversation_id,
          "request_id" => request_id,
          "content" => [%{"type" => "text", "text" => "The PDF is ready."}, block]
        },
        "tool_context" => %{"runtime_kind" => "internal", "session_id" => session_id}
      })
    end

    for {block, index} <-
          [
            base,
            Map.put(base, "path", "  "),
            Map.put(base, "path", 123),
            Map.put(base, "file_ref", %{"environment_id" => "vfs", "path" => path}),
            Map.put(base, "blob_ref", forged_ref)
          ]
          |> Enum.with_index() do
      assert {:error, reason} = send_file.(block, "invalid-file-#{index}")
      assert reason =~ "path"
      assert reason =~ "VFS"
    end

    detail =
      user_req(
        session["token"],
        :get,
        "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}"
      )
      |> expect_status(200)

    assert detail.body["messages"] == []

    assert {:ok, sent} =
             send_file.(
               base |> Map.put("path", path) |> Map.put("blob_ref", forged_ref),
               "corrected-pdf"
             )

    # A later VFS edit cannot replace the bytes of the canonical sent Message.
    seed_agent_vfs!(agent_id, %{path => "changed after send"})

    detail =
      user_req(
        session["token"],
        :get,
        "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}"
      )
      |> expect_status(200)

    assert [message] = detail.body["messages"]
    assert message["message_id"] == sent["message_id"]
    assert [_, file] = message["content"]
    refute file["blob_ref"] == forged_ref
    assert file["path"] == path

    download =
      user_req(
        session["token"],
        :get,
        "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}/messages/#{message["message_id"]}/attachments/1"
      )
      |> expect_status(200)

    assert download.body == pdf
    assert Req.Response.get_header(download, "content-type") == ["application/pdf"]

    assert Req.Response.get_header(download, "content-disposition") == [
             "attachment; filename*=UTF-8''Apple_Report_2026.pdf"
           ]

    assert Req.Response.get_header(download, "x-frame-options") == []
    assert Req.Response.get_header(download, "content-security-policy") == ["sandbox"]
  end

  @tag :worker_file_delivery
  test "an attachment over 10 MB downloads whole and in the byte ranges a video player reads" do
    %{user: user, workspace: workspace, session: session} =
      create_workspace_session("video-delivery@example.com", "Video Delivery")

    conversation = create_conversation(session, workspace)
    agent_id = workspace["router_agent_id"]
    group_id = workspace["default_group_id"]
    conversation_id = conversation["id"]
    path = "/artifacts/clip.mp4"
    size = 12_000_000
    video = :binary.copy(<<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11>>, div(size, 12))

    assert {:ok, event} =
             SalixAgent.AgentWorkspace.prepare_write_stream(
               agent_id,
               path,
               Stream.map(
                 0..(div(size, 1_000_000) - 1),
                 &binary_part(video, &1 * 1_000_000, 1_000_000)
               )
             )

    assert {:ok, _} =
             SalixAgent.AgentWorkspace.seed_operation(agent_id, "video-seed", %{}, [event])

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    assert {:ok, %{"message_id" => message_id}} =
             Salix.Bindings.AgentIMProvider.call_api(
               agent_id,
               "internal",
               "internal.send_message",
               %{
                 "connect_id" => "internal",
                 "tool_call_id" => "video-1",
                 "params" => %{
                   "conversation_id" => conversation_id,
                   "request_id" => "video-1",
                   "content" => [
                     %{
                       "type" => "file",
                       "path" => path,
                       "file_name" => "clip.mp4",
                       "mime_type" => "video/mp4"
                     }
                   ]
                 },
                 "tool_context" => %{"runtime_kind" => "internal", "session_id" => session_id}
               }
             )

    url =
      "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}/messages/#{message_id}/attachments/0"

    get = fn headers ->
      Req.request!(
        method: :get,
        url: base() <> url,
        headers: [{"authorization", "Bearer " <> session["token"]} | headers],
        decode_body: false
      )
    end

    whole = get.([]) |> expect_status(200)
    assert whole.body == video
    assert Req.Response.get_header(whole, "content-length") == [Integer.to_string(size)]
    assert Req.Response.get_header(whole, "accept-ranges") == ["bytes"]
    assert Req.Response.get_header(whole, "content-type") == ["video/mp4"]

    # A seek past the first 10 MB reads only its own span.
    span = get.([{"range", "bytes=10000000-10262143"}]) |> expect_status(206)
    assert span.body == binary_part(video, 10_000_000, 262_144)
    assert Req.Response.get_header(span, "content-range") == ["bytes 10000000-10262143/#{size}"]
    assert Req.Response.get_header(span, "content-length") == ["262144"]

    tail = get.([{"range", "bytes=-5"}]) |> expect_status(206)
    assert tail.body == binary_part(video, size - 5, 5)

    open_ended = get.([{"range", "bytes=11999990-"}]) |> expect_status(206)
    assert open_ended.body == binary_part(video, 11_999_990, 10)

    past_end = get.([{"range", "bytes=#{size}-"}]) |> expect_status(416)
    assert Req.Response.get_header(past_end, "content-range") == ["bytes */#{size}"]

    # A media element or a browser download sends no session: it reads from a
    # URL the blob store signed, which the session mints while it reads the
    # attachment. The bytes never pass through Comma.
    %{"ref" => %{"uuid" => uuid}} = event

    now = SystemsClock.system_time(:second)
    minted = user_req(session["token"], :post, url <> "/media") |> expect_status(200)
    signed = URI.parse(minted.body["url"])

    assert signed.host == "fake-store.invalid"
    assert signed.path == "/blobs/" <> uuid

    assert URI.decode_query(signed.query) == %{
             "expires_in" => "3600",
             "response-content-type" => "video/mp4",
             "response-content-disposition" => "attachment; filename*=UTF-8''clip.mp4"
           }

    assert minted.body["expires_at"] in (now + 3600)..(now + 3601)

    # Only a session that reads the attachment now mints one.
    :ok = Comma.Accounts.revoke_session(user["id"], session["id"])
    user_req(session["token"], :post, url <> "/media") |> expect_status(401)
  end

  test "explicit replies preserve their target through provider sends, retries, and Comma HTTP reads" do
    %{workspace: workspace, session: session} =
      create_workspace_session("message-replies@example.com", "Message Replies")

    conversation = create_conversation(session, workspace)
    group_id = workspace["default_group_id"]
    conversation_id = conversation["id"]
    agent_id = workspace["router_agent_id"]
    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    assert {:ok, %{"message_id" => user_message_id}} =
             SalixIM.ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "actor_type" => "user",
                 "user_id" => "current",
                 "content" => "Please review this result.",
                 "delivery_filter" => %{"participant_ids" => []}
               }
             )

    send_reply = fn target_id, request_id ->
      Salix.Bindings.AgentIMProvider.call_api(agent_id, "internal", "internal.send_message", %{
        "connect_id" => "internal",
        "tool_call_id" => request_id,
        "params" => %{
          "conversation_id" => conversation_id,
          "request_id" => request_id,
          "reply_to_message_id" => target_id,
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Reviewed."}]
        },
        "tool_context" => %{"runtime_kind" => "internal", "session_id" => session_id}
      })
    end

    assert {:ok, %{"message_id" => assistant_id}} = send_reply.(user_message_id, "reply-user")
    assert {:ok, %{"message_id" => ^assistant_id}} = send_reply.(user_message_id, "reply-user")
    assert {:ok, %{"message_id" => followup_id}} = send_reply.(assistant_id, "reply-assistant")
    assert {:error, conflict} = send_reply.(assistant_id, "reply-user")
    assert conflict =~ "different content"

    for invalid <- ["not-a-message", SalixStore.Ids.new_message_id(), 123] do
      assert {:error, _} = send_reply.(invalid, "invalid-#{inspect(invalid)}")
    end

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group_id, conversation_id)

    participant = Enum.find(participants, &(&1["agent_id"] == agent_id))

    {:ok, source} =
      SalixIM.ConversationSourceIdentity.encode(
        conversation_id,
        user_message_id,
        participant["participant_id"]
      )

    assert {:ok, %{"message_id" => ordinary_id}} =
             Salix.Bindings.AgentIMProvider.call_api(
               agent_id,
               "internal",
               "internal.send_message",
               %{
                 "connect_id" => "internal",
                 "tool_call_id" => "ordinary-reply",
                 "params" => %{
                   "conversation_id" => conversation_id,
                   "content" => [
                     %{"type" => "text", "text" => "An ordinary reply without routing metadata."}
                   ],
                   "delivery_filter" => %{"participant_ids" => []}
                 },
                 "tool_context" => %{
                   "acting" => %{
                     "kind" => "source",
                     "origin" => %{},
                     "source_message_id" => source
                   },
                   "runtime_kind" => "internal",
                   "session_id" => session_id,
                   "source_message_ids" => [source]
                 }
               }
             )

    detail =
      user_req(
        session["token"],
        :get,
        "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}/messages"
      )
      |> expect_status(200)

    messages = detail.body["data"]
    assert length(messages) == 4
    assert Enum.all?(messages, &(&1["thread_root_message_id"] == user_message_id))

    assert Enum.find(messages, &(&1["message_id"] == ordinary_id))["reply_to_message_id"] ==
             user_message_id

    assert Enum.find(messages, &(&1["message_id"] == assistant_id))["reply_to_message_id"] ==
             user_message_id

    assert Enum.find(messages, &(&1["message_id"] == followup_id))["reply_to_message_id"] ==
             assistant_id

    refute Map.has_key?(hd(messages), "reply_to_message_id")

    assert {:ok, canonical} =
             SalixIM.Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               followup_id
             )

    assert canonical["reply_to_message_id"] == assistant_id
    assert canonical["thread_root_message_id"] == user_message_id

    later_ids =
      for index <- 1..24 do
        assert {:ok, %{"message_id" => id}} = send_reply.(user_message_id, "later-#{index}")
        id
      end

    target_id = Enum.at(later_ids, 20)

    context =
      user_req(
        session["token"],
        :get,
        "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}/messages/#{target_id}/context?limit=100000"
      )
      |> expect_status(200)

    assert length(context.body["data"]) == 17
    assert Enum.all?(context.body["data"], &(&1["thread_root_message_id"] == user_message_id))
    assert List.last(context.body["data"])["message_id"] == target_id
    refute Enum.any?(context.body["data"], &(&1["message_id"] == List.last(later_ids)))

    user_req(
      session["token"],
      :get,
      "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}/messages/#{SalixStore.Ids.new_message_id()}/context"
    )
    |> expect_status(404)
  end

  test "the message list reads one sequence page with its covered span and bounds" do
    %{workspace: workspace, session: session} =
      create_workspace_session("message-pages@example.com", "Message Pages")

    conversation = create_conversation(session, workspace)
    group_id = workspace["default_group_id"]
    conversation_id = conversation["id"]

    # Message 5 is a context Message: the chat hides it, but it holds a seq.
    for index <- 1..9 do
      content = if index == 5, do: "[[comma-context]]\nhidden", else: "page message #{index}"

      assert {:ok, %{"seq" => ^index}} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 group_id,
                 conversation_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => "current",
                   "content" => content,
                   "delivery_filter" => %{"participant_ids" => []}
                 }
               )
    end

    base = "/v1/comma/groups/#{group_id}/conversations/#{conversation_id}/messages"
    read = fn query -> user_req(session["token"], :get, base <> query) |> expect_status(200) end
    seqs = fn resp -> Enum.map(resp.body["data"], & &1["seq"]) end
    bounds = %{"first" => 1, "last" => 9}

    # Without page parameters the read is unchanged.
    unpaged = read.("")
    assert seqs.(unpaged) == Enum.to_list(1..9)
    assert Map.keys(unpaged.body) == ["data"]

    around = read.("?around=5&limit=3")
    assert seqs.(around) == [4, 5, 6]

    assert Map.delete(around.body, "data") == %{
             "covered" => %{"first" => 4, "last" => 6},
             "has_older" => true,
             "has_newer" => true,
             "bounds" => bounds
           }

    head = read.("?before=3&limit=5")
    assert seqs.(head) == [1, 2]
    assert %{"covered" => %{"first" => 1, "last" => 2}, "has_older" => false} = head.body

    caught_up = read.("?after=9")

    assert caught_up.body == %{
             "data" => [],
             "covered" => nil,
             "has_older" => true,
             "has_newer" => false,
             "bounds" => bounds
           }

    assert seqs.(read.("?limit=4")) == [6, 7, 8, 9]

    # A page for a Task's Activity is the same page, its Messages cut to what the Activity reads.
    activity = read.("?before=3&limit=5&view=activity")
    assert seqs.(activity) == [1, 2]
    assert Map.delete(activity.body, "data") == Map.delete(head.body, "data")
    assert seqs.(read.("?after=7&limit=500")) == [8, 9]

    user_req(session["token"], :get, base <> "?around=10") |> expect_status(404)

    # Errors name the HTTP parameters.
    for {query, error} <- [
          {"?before=3&after=1", "at most one of before, after, around is allowed"},
          {"?before=0", "before must be a positive integer"},
          {"?after=abc", "after must be a positive integer"},
          {"?around=-1", "around must be a positive integer"},
          {"?limit=0", "limit must be a positive integer"},
          # Nested query parameters decode to maps and lists, not strings.
          {"?before[x]=3", "before must be a positive integer"},
          {"?after[]=3", "after must be a positive integer"},
          {"?limit[x]=5", "limit must be a positive integer"},
          {"?view=full", "view must be activity"}
        ] do
      response = user_req(session["token"], :get, base <> query) |> expect_status(400)
      assert response.body == %{"error" => error}
    end
  end

  test "the message page read has the list read's authorization" do
    %{workspace: workspace, session: session} =
      create_workspace_session("message-pages-owner@example.com", "Message Page Owner")

    %{session: outsider} =
      create_workspace_session("message-pages-outsider@example.com", "Message Page Outsider")

    conversation = create_conversation(session, workspace)
    group_id = workspace["default_group_id"]

    assert {:ok, _} =
             SalixIM.ConversationServer.append_group_conversation_message(
               group_id,
               conversation["id"],
               %{
                 "actor_type" => "user",
                 "user_id" => "current",
                 "content" => "private",
                 "delivery_filter" => %{"participant_ids" => []}
               }
             )

    base = "/v1/comma/groups/#{group_id}/conversations/#{conversation["id"]}/messages"
    unpaged = user_req(outsider["token"], :get, base)
    assert unpaged.status in [403, 404]

    for query <- ["?limit=1", "?around=1", "?after=1", "?before=1"] do
      response = user_req(outsider["token"], :get, base <> query)
      assert response.status == unpaged.status
      refute Map.has_key?(response.body, "data")
    end
  end

  defp create_workspace_session(email, title) do
    user =
      admin_req(:post, "/v1/comma/admin/users", json: %{"email" => email, "name" => title})
      |> expect_status(201)
      |> Map.fetch!(:body)

    workspace = create_ready_workspace!(user["id"], %{"name" => title})

    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    workspace = CommaWeb.TestWorkers.with_default_worker!(workspace)

    session =
      admin_req(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", json: %{})
      |> expect_status(201)
      |> Map.fetch!(:body)

    %{user: user, workspace: workspace, session: session}
  end

  defp create_conversation(session, workspace) do
    user_req(
      session["token"],
      :post,
      "/v1/comma/groups/#{workspace["default_group_id"]}/assistant-chat",
      json: %{}
    )
    |> expect_status(200)
    |> Map.fetch!(:body)
  end

  defp salix_conversation_id(%{"id" => conversation_id}), do: conversation_id

  defp admin_req(method, path, opts), do: req(@admin_token, method, path, opts)
  defp user_req(token, method, path, opts \\ []), do: req(token, method, path, opts)

  defp req(token, method, path, opts) do
    headers = [{"authorization", "Bearer " <> token}]
    CommaWeb.TestSupport.RouterClient.request!(method, path, [headers: headers] ++ opts)
  end

  defp seed_agent_vfs!(agent_id, files) do
    events =
      Enum.map(files, fn {path, body} ->
        assert {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(agent_id, path, body)
        event
      end)

    assert {:ok, _result} =
             SalixAgent.AgentWorkspace.seed_operation(
               agent_id,
               "comma-message-resource-test:" <>
                 Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
               %{},
               events
             )
  end

  defp expect_status(resp, status) do
    assert resp.status == status, inspect(resp.body)
    resp
  end

  defp base, do: CommaWeb.Application.base_url()

  defp ensure_fake_s3! do
    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
