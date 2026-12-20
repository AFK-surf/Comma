defmodule SalixIM.TaskExecutionTest do
  use SystemsClock.Case, async: false
  require SystemsClock

  use SalixAgent.TestSupport.Settle
  alias SalixIM.{Conversations, ConversationServer, Provider, RouterConversationInput}
  alias SalixStore.{CasRecord, Ids, Keys}

  defmodule Owner do
    def authorize_owner(group, user) do
      if SystemsRuntime.get_env(:salix_im, :task_execution_test_owner) == {group, user},
        do: :ok,
        else: {:error, :not_owner}
    end

    def conversation_members(group, conversation, "comma_user|" <> user = principal) do
      with {:ok, rec} <- SalixIM.GroupDirectory.get_group(group),
           {:ok, ^conversation} <- SalixIM.ConversationIds.group_router(rec),
           :ok <- authorize_owner(group, user),
           do: [principal],
           else: (_ -> nil)
    end

    def conversation_members(_, _, _), do: nil

    def direct_members(group, connect, [peer], "comma_user|" <> user = principal) do
      if authorize_owner(group, user) == :ok and
           SystemsRuntime.get_env(:salix_im, :task_execution_test_link) == {connect, peer},
         do: [principal]
    end

    def direct_members(_, _, _, _), do: nil
  end

  defmodule UnavailableTaskLoops do
    def task_loops(_group, _conversations), do: {:error, :unavailable}
  end

  defmodule DelegatedReadFaultS3 do
    @moduledoc false
    alias SalixStore.S3.Fake

    def list(prefix, opts \\ []), do: Fake.list(prefix, opts)
    def put(key, body, opts \\ []), do: Fake.put(key, body, opts)
    def head(key), do: Fake.head(key)
    def delete(key, opts \\ []), do: Fake.delete(key, opts)

    def get(key, opts \\ []) do
      case SystemsRuntime.get_env(:salix_im, :task_execution_fault) do
        {^key, counter} ->
          if :atomics.sub_get(counter, 1, 1) >= 0 do
            {:error, :storage_unavailable}
          else
            Fake.get(key, opts)
          end

        _ ->
          Fake.get(key, opts)
      end
    end
  end

  defmodule Delivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    # Every delivery is reported to the test. Only the agent a test explicitly
    # names is also handed to the real runtime, so a test that wants a Session
    # activated gets one without every other test paying for a round.
    def deliver(agent_id, payload, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :task_execution_test_pid),
        {:delivered, agent_id, payload}
      )

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :task_execution_test_pid),
        {:source_delivery, agent_id, payload, opts[:source_message_id]}
      )

      if agent_id == SystemsRuntime.get_env(:salix_im, :task_execution_test_runtime_agent),
        do: SalixAgent.deliver(agent_id, payload, opts),
        else: {:ok, %{}}
    end
  end

  # Captures the tools the round actually offered the model.
  defmodule CaptureLLM do
    @behaviour SalixAgent.LLM

    @impl true
    def complete(messages, tools), do: complete_stream(messages, tools, fn _ -> :ok end, [])

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(_messages, tools, _on_delta, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :task_execution_test_pid),
        {:offered_tools, tools}
      )

      {:assistant, "done",
       [%{id: "task-execution-end-turn", name: "end_turn", args: %{"outcome" => "done"}}]}
    end
  end

  defmodule ProviderAppStore do
    def get_feishu_tenant_app(_tenant),
      do: {:ok, %{"app_id" => "cli1", "app_secret" => "test-secret"}}
  end

  # The schedule application adds only the ordinary command envelope here.
  # Task identity, participants, source protection and delivery use real owners.
  defmodule TaskCreate do
    def personal_computers(_scope),
      do: {:ok, SystemsRuntime.get_env(:salix_im, :task_execution_test_computers, [])}

    def runs_on(_scope, request), do: {:ok, request}

    def create_task_conversation(group, router, worker, attrs) do
      with {:ok, id} <-
             SalixIM.ConversationServer.reserve_task_conversation_id(group, router, worker, attrs) do
        # Model a durable grant written before the operation split, at the same
        # persistence boundary. The command still uses normal source protection.
        attrs =
          if SystemsRuntime.get_env(:salix_im, :task_execution_test_legacy_grant, false) do
            update_in(attrs, ["source_refs", "task_execution", "requests"], fn requests ->
              Enum.map(requests, &Map.put(&1, "api", "slack.post_message"))
            end)
          else
            attrs
          end

        SalixIM.TaskConversationInput.create_with_id(
          group,
          id,
          router,
          worker,
          attrs
          |> Map.put("schedule", %{"schedule_id" => nil, "command" => attrs["content"]})
          |> Map.put("initial_message_attrs", %{
            "kind" => "message",
            "actor_type" => "agent",
            "agent_id" => router,
            "content" => attrs["content"],
            "client_request_id" => "delegate-task-" <> id,
            "metadata" => %{"message_type" => "task_command"}
          })
        )
      end
    end
  end

  defmodule TelegramAPI do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _) do
      {:ok, raw, conn} = read_body(conn)

      body =
        cond do
          String.starts_with?(conn.request_path, "/api/") -> URI.decode_query(raw)
          raw == "" -> %{}
          true -> Jason.decode!(raw)
        end

      response =
        cond do
          conn.request_path == "/api/conversations.info" ->
            %{
              "ok" => true,
              "channel" => %{"id" => "C1", "is_private" => false, "is_member" => true}
            }

          conn.request_path == "/api/conversations.members" ->
            %{"ok" => true, "members" => ["U1"]}

          conn.request_path == "/api/chat.postMessage" ->
            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:salix_im, :task_execution_test_pid),
              {:slack, body}
            )

            %{"ok" => true, "channel" => body["channel"], "ts" => "123.456"}

          conn.request_path == "/open-apis/im/v1/messages" ->
            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:salix_im, :task_execution_test_pid),
              {:feishu, body, conn.query_string}
            )

            %{"code" => 0, "data" => %{"message_id" => "om1"}}

          # Every other Feishu or Lark call: the chat is a public group, a
          # message is of that chat, and a send succeeds.
          String.starts_with?(conn.request_path, ["/open-apis/", "/lark-apis/"]) ->
            [_, prefix | _] = String.split(conn.request_path, "/", parts: 3)

            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:salix_im, :task_execution_test_pid),
              {:suite_api, prefix, conn.method, conn.request_path, body}
            )

            %{
              "code" => 0,
              "data" => %{
                "chat_id" => "oc_1",
                "chat_type" => "public",
                "chat_mode" => "group",
                "name" => "Team",
                "message_id" => "om_sent",
                "items" => [%{"message_id" => "om_source", "chat_id" => "oc_1"}]
              }
            }

          true ->
            SystemsRuntime.Proc.send(
              SystemsRuntime.fetch_env!(:salix_im, :task_execution_test_pid),
              {:telegram, body}
            )

            %{"ok" => true, "result" => %{"message_id" => 42}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(response))
    end
  end

  setup do
    SalixIM.TestSupport.Fleet.stop_all!()
    SalixAgent.TestSupport.stop_all_agents()
    start_supervised!(SalixStore.S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()

    overrides = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_im, :conversation_placement, SalixIM.ConversationPlacement.LocalFleet},
      {:salix_im, :agent_delivery_mod, Delivery},
      {:salix_im, :task_create_mod, TaskCreate},
      {:salix_im, :task_execution_owner_mod, Owner},
      {:salix_im, :provider_app_store_mod, ProviderAppStore},
      {:salix_im, :meeting_preparation_authority_mod, nil},
      {:salix_im, :protected_source_ref_contracts,
       [
         SalixIM.TaskExecution,
         SalixIM.TaskReplySource,
         SalixIM.TaskRequesterRefs
       ]},
      {:salix_im, :task_execution_test_pid, SystemsRuntime.Proc.self()},
      {:salix_agent, :im_provider_mod, Provider},
      {:salix_agent, :llm, CaptureLLM}
    ]

    previous =
      Enum.map(overrides, fn {app, key, _} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    for {app, key, val} <- overrides, do: SystemsRuntime.put_env(app, key, val)
    old_api = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
    old_slack_api = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    old_feishu_api = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    old_lark_api = SystemsRuntime.get_env(:salix_im, :lark_api_base_url)

    base_url = SalixIM.TestSupport.BanditServer.serve_shared_plug!(TelegramAPI)
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()

    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, base_url)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "#{base_url}/api")
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, "#{base_url}/lark-apis")

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- [
            {:salix_im, :telegram_api_base_url, old_api},
            {:salix_im, :slack_api_base_url, old_slack_api},
            {:salix_im, :feishu_api_base_url, old_feishu_api},
            {:salix_im, :lark_api_base_url, old_lark_api} | previous
          ] do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end

      SystemsRuntime.delete_env(:salix_im, :task_execution_test_owner)
      SystemsRuntime.delete_env(:salix_im, :task_execution_test_link)
      SystemsRuntime.delete_env(:salix_im, :task_execution_test_runtime_agent)
      SystemsRuntime.delete_env(:salix_im, :task_execution_test_legacy_grant)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group), &Map.put(&1, "router_agent_id", router["agent_id"]))

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Worker",
        "role" => "worker"
      })

    user = "usr_task_execution_owner"
    SystemsRuntime.put_env(:salix_im, :task_execution_test_owner, {group, user})
    connect = Ids.new_connect_id()

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(group, connect), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "connect_id" => connect,
        "provider" => "telegram",
        "status" => "connected",
        "bot_token" => "test-token",
        "bot_user_id" => "bot1",
        "managed_by" => "comma_product",
        "managed_peer_id" => "123"
      })

    %{
      tenant: tenant,
      group: group,
      router: router["agent_id"],
      worker: worker["agent_id"],
      user: user,
      connect: connect
    }
  end

  # Without a current grant the Worker keeps only the reads of the connect.
  defp assert_no_execution_grant(f, context) do
    assert {:ok, connects} = Provider.list_connects(f.worker, context)
    refute Enum.any?(connects, &Map.has_key?(&1, "task_execution_requests"))
    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("telegram", f.worker, context)
    assert Enum.all?(apis, &(&1["safety"] == "read"))
  end

  test "a Task keeps the provider that asked for it in the user chat as its origin", f do
    own = router_context_saying(f, "Summarize today's notes")
    chat = SalixStore.ActingPerson.origin(own)["conversation_id"]
    assert origin_provider(f, router_create_task(f, own)) == "comma"

    # The Linear bridge hands an issue to the Router in a user chat as a
    # Linear user's Message.
    {:ok, linear} =
      ConversationServer.ensure_group_conversation_provider_participant(
        f.group,
        chat,
        SalixIM.ProviderConversationInput.provider_participant(
          %{"provider" => "linear", "agent_session_id" => "sess-1", "surface" => "chat"},
          %{
            "role_label" => "linear_agent",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          }
        )
      )

    {:ok, _} =
      ConversationServer.append_group_conversation_message(f.group, chat, %{
        "kind" => "message",
        "participant_id" => linear["participant_id"],
        "actor_type" => "provider_user",
        "provider" => "linear",
        "user_id" => "linear-user-1",
        "user_name" => "Linear user",
        "content" => [%{"type" => "text", "text" => "ENG-1: Fix login redirect"}],
        "metadata" => %{"provider" => "linear", "linear_agent_session_id" => "sess-1"},
        "source_message_id" => "linear_agent_session:sess-1:request"
      })

    router = f.router

    settle_receive(
      {:delivered, ^router, %{trusted_origin: %{"provider" => "internal"}} = payload}
    )

    origin = payload.trusted_origin
    assert origin["source_actor_type"] == "provider_user"

    assert %{"namespace" => "linear_user", "subject_id" => "linear-user-1"} =
             origin["principal_ref"]

    refute Map.has_key?(origin["principal_ref"], "connect_id")
    assert origin["authority"] == %{"integrity" => "data"}
    assert SalixAgent.Principal.from_origin(origin) == nil

    from_linear = tool_context(f, router, payload)
    assert origin_provider(f, router_create_task(f, from_linear)) == "linear"
  end

  test "Comma owner request creates a Task whose Worker discovers and removes the exact Telegram keyboard",
       f do
    {task, context} = create_task(f)
    assert {:ok, connects} = Provider.list_connects(f.worker, context)
    assert Enum.any?(connects, &(&1["connect_id"] == f.connect))
    # The Task grants its one write beside the reads every Worker holds.
    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("telegram", f.worker, context)

    assert [%{"name" => "telegram.remove_reply_keyboard"}] =
             Enum.reject(apis, &(&1["safety"] == "read"))

    assert {:ok, %{"message_id" => 42}} = remove_keyboard(f, context)

    settle_receive(
      {:telegram, %{"chat_id" => "123", "reply_markup" => %{"remove_keyboard" => true}}}
    )

    assert {:error, _} = remove_keyboard(f, context, %{"chat_id" => "other"})
    assert {:error, _} = remove_keyboard(f, context, %{"message_thread_id" => 7})
    assert {:error, _} = remove_keyboard(f, %{})
    settle_refute_receive({:telegram, _}, 20)
    {:ok, record} = Conversations.get_group_conversation_record(f.group, task["conversation_id"])
    assert record["owner_user_id"] == f.user
    assert get_in(record, ["source_refs", "task_execution", "requester_id"]) == f.user
  end

  test "delegated connect first-read failure marks platform unknown without disclosing unconfirmed writes or degrading other platforms, and recovers",
       f do
    slack_connect = Ids.new_connect_id()

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(f.group, slack_connect), %{
        "tenant_id" => f.tenant,
        "group_id" => f.group,
        "connect_id" => slack_connect,
        "provider" => "slack",
        "workspace_id" => "T1",
        "connect_generation" => "generation1",
        "bot_token" => "xoxb-test",
        "app_id" => "A1",
        "oauth_completed_at" => 1,
        "inbound_agent_id" => f.router
      })

    {_task, context} = create_task(f)
    fault_key = Keys.ctl_im_connect(f.group, f.connect)
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    counter = :atomics.new(1, [])
    :atomics.put(counter, 1, 1)

    SystemsRuntime.put_env(:salix_store, :s3_backend, DelegatedReadFaultS3)
    SystemsRuntime.put_env(:salix_im, :task_execution_fault, {fault_key, counter})

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
      SystemsRuntime.delete_env(:salix_im, :task_execution_fault)
    end)

    assert {:ok, degraded} = Provider.discovery_catalog(f.worker, context)
    assert "telegram" in degraded.unknown_providers
    assert Enum.any?(degraded.connects, &(&1["provider"] == "internal"))

    assert Enum.any?(
             degraded.connects,
             &(&1["provider"] == "slack" and &1["connect_id"] == slack_connect)
           )

    assert is_list(degraded.manuals["slack"]["apis"])

    degraded_tg_apis = degraded.manuals["telegram"]["apis"]
    assert Enum.any?(degraded_tg_apis, &(&1["safety"] == "read"))
    refute Enum.any?(degraded_tg_apis, &(&1["name"] == "telegram.remove_reply_keyboard"))

    # Subsequent catalog read after the transient fault recovers and restores the granted write.
    assert {:ok, recovered} = Provider.discovery_catalog(f.worker, context)
    refute "telegram" in recovered.unknown_providers
    assert Enum.any?(recovered.connects, &(&1["connect_id"] == f.connect))

    assert Enum.any?(
             recovered.manuals["telegram"]["apis"],
             &(&1["name"] == "telegram.remove_reply_keyboard")
           )
  end

  for {legacy, threaded} <- [{false, true}, {true, true}, {true, false}] do
    @tag legacy_slack_grant: legacy, threaded_slack_grant: threaded
    test "Slack grant legacy=#{legacy} threaded=#{threaded} preserves its exact target", f do
      SystemsRuntime.put_env(:salix_im, :task_execution_test_legacy_grant, f.legacy_slack_grant)

      api =
        if f.threaded_slack_grant, do: "slack.reply_message", else: "slack.post_channel_message"

      target =
        if f.threaded_slack_grant,
          do: %{"channel" => "C1", "thread_ts" => "100.200"},
          else: %{"channel" => "C1"}

      connect = Ids.new_connect_id()

      {:ok, _} =
        CasRecord.create(Keys.ctl_im_connect(f.group, connect), %{
          "tenant_id" => f.tenant,
          "group_id" => f.group,
          "connect_id" => connect,
          "provider" => "slack",
          "workspace_id" => "T1",
          "connect_generation" => "generation1",
          "bot_token" => "xoxb-test",
          "app_id" => "A1",
          "oauth_completed_at" => 1,
          "inbound_agent_id" => f.router
        })

      {task, context} =
        create_task(f, %{
          "execution_requests" => [
            %{
              "api" => api,
              "connect_id" => connect,
              "params" => target
            }
          ]
        })

      {:ok, stored} =
        Conversations.get_group_conversation_record(f.group, task["conversation_id"])

      [stored_request] = get_in(stored, ["source_refs", "task_execution", "requests"])

      assert stored_request["api"] ==
               if(f.legacy_slack_grant, do: "slack.post_message", else: api)

      ctx = runtime_context(f, context, "worker")

      args = Map.merge(target, %{"connect_id" => connect, "text" => "done"})

      result = execute(ctx, "im_api." <> api, args)
      assert result.status == "completed", inspect(result)
      settle_receive({:slack, sent})
      assert Map.take(sent, ["channel", "thread_ts"]) == target

      opposite =
        if f.threaded_slack_grant, do: "slack.post_channel_message", else: "slack.reply_message"

      opposite_args =
        if f.threaded_slack_grant,
          do: Map.delete(args, "thread_ts"),
          else: Map.put(args, "thread_ts", "100.200")

      denied = execute(ctx, "im_api." <> opposite, opposite_args)
      assert denied.error or denied.status == "guidance", inspect(denied)

      for params <- [
            Map.delete(args, "channel"),
            Map.put(args, "channel", "C2"),
            Map.put(args, "thread_ts", "other"),
            Map.put(args, "metadata", %{})
          ] do
        result = execute(ctx, "im_api." <> api, params)
        assert result.error or result.status == "guidance", inspect(result)
      end

      settle_refute_receive({:slack, _}, 20)

      {:ok, _} =
        CasRecord.update(
          Keys.ctl_im_connect(f.group, connect),
          &Map.put(&1, "connect_generation", "generation2")
        )

      assert {:ok, manual} = Provider.provider_manual("slack", f.worker, context)
      refute Enum.any?(manual["apis"], &(&1["name"] == api))
      result = execute(ctx, "im_api." <> api, args)
      assert result.error or result.status == "guidance", inspect(result)
      settle_refute_receive({:slack, _}, 20)
    end
  end

  describe "which of the person's computers" do
    setup do
      SystemsRuntime.put_env(:salix_im, :task_execution_test_computers, [
        %{
          "device_id" => "dev_mbp",
          "station_id" => "aaa",
          "name" => "MacBook Pro",
          "os" => "darwin"
        },
        %{
          "device_id" => "dev_mini",
          "station_id" => "bbb",
          "name" => "Mac mini",
          "os" => "darwin"
        }
      ])

      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :task_execution_test_computers) end)
    end

    test "a Router's Task aimed at one computer is refused until the person says which", f do
      create = fn context, params ->
        Provider.call_api(f.router, "internal", "internal.task.create", %{
          "connect_id" => "internal",
          "tool_context" => context,
          "params" => Map.merge(%{"agent_id" => f.worker}, params)
        })
      end

      inside = %{"content" => "在 station:bbb 上跑起来", "runs_on" => %{"kind" => "salix"}}

      on_mini = %{
        "content" => "跑起来",
        "runs_on" => %{"kind" => "station", "device_id" => "dev_mini"}
      }

      asked = router_context_saying(f, "把 iOS 版本在我 Mac 上跑起来")
      assert {:error, message} = create.(asked, inside)
      assert message =~ "question card"
      assert message =~ "Mac mini"
      assert {:error, message} = create.(asked, on_mini)
      assert message =~ "question card"

      # A Task that aims at no computer is not held up.
      assert {:ok, _} =
               create.(asked, %{"content" => "写一份总结", "runs_on" => %{"kind" => "salix"}})

      flush_deliveries(f.worker)

      assert {:ok, _} = create.(router_context_saying(f, "用 mini 跑"), inside)
    end
  end

  # A Feishu, Lark or Slack requester has no device timezone, so the Task card
  # showed an interval Loop's next run in UTC.
  test "a Router can state the requester's timezone for the Task card, never as local time", f do
    create = fn params ->
      Provider.call_api(f.router, "internal", "internal.task.create", %{
        "connect_id" => "internal",
        "tool_context" => router_context_saying(f, "每 15 分钟查一次余额"),
        "params" =>
          Map.merge(
            %{"agent_id" => f.worker, "content" => "查余额", "runs_on" => %{"kind" => "salix"}},
            params
          )
      })
    end

    assert {:error, message} = create.(%{"requester_timezone" => "Shanghai"})
    assert message =~ "requester_timezone must be an IANA timezone name"

    assert {:ok, %{"conversation_id" => id}} =
             create.(%{"requester_timezone" => "Asia/Shanghai"})

    {:ok, task} = Conversations.get_group_conversation(f.group, id)
    assert get_in(task, ["metadata", "origin", "stated_timezone"]) == "Asia/Shanghai"
    refute get_in(task, ["metadata", "origin", "client_timezone"])
  end

  # A Feishu, Lark or Slack requester has no device timezone: a cron Loop that
  # names none runs in the timezone the Router stated for them.
  test "a cron Loop without a timezone runs in the requester's stated timezone", f do
    assert {:ok, %{"loop" => %{"cadence" => cadence}}} =
             Provider.call_api(f.router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_context" => router_context_saying(f, "每天早上 9 点查一次余额"),
               "params" => %{
                 "agent_id" => f.worker,
                 "content" => "查余额",
                 "runs_on" => %{"kind" => "salix"},
                 "requester_timezone" => "Asia/Shanghai",
                 "loop" => %{"cadence" => %{"cron" => "0 9 * * *"}}
               }
             })

    assert cadence == %{"cron" => "0 9 * * *", "timezone" => "Asia/Shanghai"}
  end

  test "Task admission rejects unsupported scopes and cannot widen an exact retry", f do
    context = router_request_context(f)
    params = task_params(f)

    call = fn args, ctx ->
      Provider.call_api(f.router, "internal", "internal.task.create", %{
        "connect_id" => "internal",
        "tool_context" => ctx,
        "params" => args
      })
    end

    for changed <- [
          put_in(params, ["execution_requests", Access.at(0), "api"], "telegram.get_chat"),
          put_in(params, ["execution_requests", Access.at(0), "params"], %{"chat_id" => "other"}),
          Map.put(
            params,
            "execution_requests",
            List.duplicate(hd(params["execution_requests"]), 21)
          ),
          Map.put(params, "schedule", %{"interval_minutes" => 5})
        ] do
      assert {:error, _} = call.(changed, context)
    end

    assert {:error, _} = call.(params, Map.put(context, "session_id", Ids.new_session_id()))
    assert {:error, _} = call.(params, Map.put(context, "source_message_ids", []))

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(f.group), &Map.put(&1, "router_agent_id", f.worker))

    assert {:error, _} = call.(params, context)

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(f.group), &Map.put(&1, "router_agent_id", f.router))

    SystemsRuntime.delete_env(:salix_im, :task_execution_test_owner)
    assert {:error, _} = call.(params, context)
    SystemsRuntime.put_env(:salix_im, :task_execution_test_owner, {f.group, f.user})
    assert {:ok, first} = call.(params, context)
    assert {:ok, retry} = call.(params, context)
    assert first["conversation_id"] == retry["conversation_id"]
    changed = put_in(params, ["execution_requests", Access.at(0), "api"], "telegram.send_message")
    assert {:error, _} = call.(changed, context)
    {:ok, saved} = Conversations.get_group_conversation_record(f.group, first["conversation_id"])

    assert hd(saved["source_refs"]["task_execution"]["requests"])["api"] ==
             "telegram.remove_reply_keyboard"
  end

  test "old source, different Session, revoked owner and rebound account cannot execute", f do
    {_task, context} = create_task(f)

    for changed <- [
          Map.put(context, "session_id", Ids.new_session_id()),
          put_in(context, ["acting", "source_message_id"], "another-source"),
          Map.put(context, "source_message_ids", [])
        ] do
      assert {:error, _} = remove_keyboard(f, changed)
    end

    SystemsRuntime.delete_env(:salix_im, :task_execution_test_owner)
    assert {:error, _} = remove_keyboard(f, context)
    assert_no_execution_grant(f, context)
    SystemsRuntime.put_env(:salix_im, :task_execution_test_owner, {f.group, f.user})

    {:ok, _} =
      CasRecord.update(
        Keys.ctl_im_connect(f.group, f.connect),
        &Map.put(&1, "bot_user_id", "another-bot")
      )

    assert {:error, _} = remove_keyboard(f, context)
    settle_refute_receive({:telegram, _}, 20)
  end

  test "cancellation and generic source-ref forgery cannot keep or add execution access", f do
    {task, context} = create_task(f)
    id = task["conversation_id"]
    {:ok, record} = Conversations.get_group_conversation_record(f.group, id)
    refs = record["source_refs"]
    forged = put_in(refs, ["task_execution", "requests"], [])

    assert {:error, _} =
             ConversationServer.update_group_conversation(f.group, id, %{"source_refs" => forged})

    assert {:ok, _} =
             ConversationServer.update_group_conversation(f.group, id, %{"status" => "cancelled"})

    assert {:error, _} = remove_keyboard(f, context)
    assert_no_execution_grant(f, context)
    settle_refute_receive({:telegram, _}, 20)
  end

  test "a call that binds the acting person apart keeps the signed Task command's grant beside other pending inputs",
       f do
    {_task, context} = create_task(f)
    command = SalixStore.ActingPerson.source_message_id(context)
    origin = SalixStore.ActingPerson.origin(context)

    # Another input of the same Session is still pending and is the last
    # source the call names, as in a CMFT call bound to the Task command.
    replies = [command, "src_other_pending"]

    pending =
      f
      |> runtime_context(context, "worker")
      |> Map.merge(%{source_message_ids: replies})

    bound = SalixAgent.SessionToolExecution.bind_requester(pending, [command], origin)
    unbound = SalixAgent.SessionToolExecution.bind_requester(pending, [], nil)

    # Replies keep the call's sources; the grant pairs the command with its origin.
    assert bound.source_message_ids == replies
    assert SalixStore.ActingPerson.source_message_id(bound) == command

    delegated = fn ctx ->
      result = execute(ctx, "im.connects_list", %{})
      refute result.error, inspect(result)

      result.content
      |> Jason.decode!()
      |> Map.fetch!("connects")
      |> Enum.any?(&Map.has_key?(&1, "task_execution_requests"))
    end

    assert delegated.(bound)
    refute delegated.(unbound)

    args = %{"connect_id" => f.connect, "chat_id" => "123", "text" => "done"}
    sent = execute(bound, "im_api.telegram.remove_reply_keyboard", args)
    assert sent.status == "completed", inspect(sent)
    settle_receive({:telegram, %{"chat_id" => "123"}})

    refused = execute(unbound, "im_api.telegram.remove_reply_keyboard", args)
    assert refused.error or refused.status == "guidance", inspect(refused)
    settle_refute_receive({:telegram, _}, 20)
  end

  test "a Worker's turn in an ordinary Task names the person whose request created it", f do
    {_task, context} = create_task(f, %{"execution_requests" => nil})

    assert {:ok, user} = SalixIM.TaskExecution.task_requester(context)
    assert user == f.user

    previous = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, UnavailableTaskLoops)

    try do
      assert {:error, :requester_required} = SalixIM.TaskExecution.task_requester(context)
    after
      SystemsRuntime.put_env(:salix_im, :task_loops_mod, previous)
    end

    # Another Session, a turn that did not consume the command, or the Router
    # itself names no one.
    assert {:error, :requester_required} =
             SalixIM.TaskExecution.task_requester(Map.put(context, "session_id", "another"))

    assert {:error, :requester_required} =
             SalixIM.TaskExecution.task_requester(Map.put(context, "source_message_ids", []))

    assert {:error, :requester_required} =
             SalixIM.TaskExecution.task_requester(Map.put(context, "agent_id", f.router))
  end

  test "oauth_requester_context/1 returns requester and source_refs", f do
    {task, context} = create_task(f, %{"execution_requests" => nil})

    {:ok, stored} =
      SalixIM.Conversations.get_group_conversation_record(f.group, task["conversation_id"])

    assert {:ok, requester, source_refs} = SalixIM.TaskExecution.oauth_requester_context(context)
    assert requester == "comma_user|" <> f.user
    assert is_map(source_refs)
    assert source_refs == stored["source_refs"]

    assert {:error, :requester_required} =
             SalixIM.TaskExecution.oauth_requester_context(Map.put(context, "session_id", "bad"))
  end

  test "a later command the Router sends into the Task names no one", f do
    {task, _context} = create_task(f, %{"execution_requests" => nil})

    # The Router continues the Task, as it does for another member's request or
    # after a Worker's report: that command is not the creator's own request.
    assert {:ok, _} =
             Provider.call_api(f.router, "internal", "internal.send_message", %{
               "connect_id" => "internal",
               "tool_context" => router_request_context(f),
               "params" => %{
                 "conversation_id" => task["conversation_id"],
                 "content" => [%{"type" => "text", "text" => "Now read the other chat"}]
               }
             })

    worker = f.worker
    settle_receive({:delivered, ^worker, payload})
    follow_up = tool_context(f, worker, payload)

    assert {:error, :requester_required} = SalixIM.TaskExecution.task_requester(follow_up)
  end

  test "after a manual end the Router changes the status only in a human-started turn", f do
    {task, _worker_ctx} = create_task(f)
    id = task["conversation_id"]
    {:ok, current} = Conversations.get_group_conversation_record(f.group, id)

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.set_task_status(
               f.group,
               id,
               "completed",
               current["updated_at"],
               f.user
             )

    {:ok, report} =
      ConversationServer.append_group_conversation_agent_message(f.group, id, f.worker, %{
        "content" => "Late Worker result",
        "client_request_id" => Ids.new_message_id()
      })

    router = f.router
    report_id = report["message_id"]

    settle_receive(
      {:delivered, ^router, %{trusted_origin: %{"message_id" => ^report_id}} = report_payload}
    )

    reopen = fn context ->
      Provider.call_api(router, "internal", "internal.update_conversation", %{
        "connect_id" => "internal",
        "tool_context" => context,
        "params" => %{"conversation_id" => id, "status" => "active"}
      })
    end

    assert {:error, _} = reopen.(tool_context(f, router, report_payload))

    forged =
      put_in(
        tool_context(f, router, report_payload),
        ["acting", "origin", "source_message_id"],
        "other"
      )

    assert {:error, _} = reopen.(forged)

    assert {:ok, %{"status" => "completed"}} =
             Conversations.get_group_conversation_record(f.group, id)

    # Drop the Router's earlier Task deliveries so the next one is the user's.
    flush_deliveries(router)
    human = router_request_context(f)
    assert SalixStore.ActingPerson.origin(human)["source_actor_type"] == "user"
    assert {:ok, %{"status" => "active"}} = reopen.(human)
  end

  defp create_task(f, extra \\ %{}) do
    context = router_request_context(f)
    params = Map.merge(task_params(f), extra)

    assert {:ok, task} =
             Provider.call_api(f.router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_context" => context,
               "params" => params
             })

    worker = f.worker
    settle_receive({:delivered, ^worker, worker_payload})
    {task, tool_context(f, worker, worker_payload)}
  end

  defp router_create_task(f, context) do
    assert {:ok, %{"conversation_id" => task_id}} =
             Provider.call_api(f.router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_context" => context,
               "params" => Map.put(task_params(f), "execution_requests", nil)
             })

    worker = f.worker
    settle_receive({:delivered, ^worker, _payload})
    task_id
  end

  defp origin_provider(f, task_id) do
    {:ok, task} = Conversations.get_group_conversation_record(f.group, task_id)
    get_in(task, ["metadata", "origin", "provider"])
  end

  defp runtime_context(f, context, role) do
    origin = SalixStore.ActingPerson.origin(context)
    source = SalixStore.ActingPerson.source_message_id(context)

    {:ok, message} =
      Conversations.get_group_conversation_message(
        f.group,
        origin["conversation_id"],
        origin["message_id"]
      )

    input = %{
      id: 1,
      role: "user",
      content: message["content"],
      source_message_id: source,
      trusted_origin: origin
    }

    ctx =
      %{
        agent_id: context["agent_id"],
        session_id: context["session_id"],
        tenant_id: f.tenant,
        group_id: f.group,
        role: role,
        runtime_kind: :internal,
        acting: {:person, origin, source},
        source_message_ids: context["source_message_ids"],
        input_messages: [input]
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    Map.put(ctx, :tool_disclosure, SalixAgent.ToolDisclosure.materialize(role, :internal, ctx))
  end

  defp execute(ctx, name, args) do
    [result] =
      SalixAgent.SessionToolDispatch.execute(
        [%{id: Ids.new_message_id(), name: name, args: args}],
        ctx
      )

    result
  end

  defp router_request_context(f), do: router_context_saying(f, "清除我 Telegram 里的定位测试键盘")

  defp router_context_saying(f, content) do
    {:ok, _} =
      RouterConversationInput.append_user_message(f.group, %{
        "user_id" => f.user,
        "content" => content,
        "client_request_id" => Ids.new_message_id()
      })

    router = f.router
    settle_receive({:delivered, ^router, payload})
    tool_context(f, router, payload)
  end

  defp task_params(f) do
    %{
      "agent_id" => f.worker,
      "content" => "移除 Telegram 定位测试键盘，验证接口回执，然后报告。",
      "runs_on" => %{"kind" => "default"},
      "execution_requests" => [
        %{
          "api" => "telegram.remove_reply_keyboard",
          "connect_id" => f.connect,
          "params" => %{"chat_id" => "123"}
        }
      ]
    }
  end

  defp flush_deliveries(agent) do
    SystemsClock.vreceive do
      {:delivered, ^agent, _payload} -> flush_deliveries(agent)
    after
      200 -> :ok
    end
  end

  defp tool_context(f, agent, payload) do
    %{
      "agent_id" => agent,
      "tenant_id" => f.tenant,
      "group_id" => f.group,
      "session_id" => payload[:session_id],
      "acting" =>
        SalixStore.ActingPerson.encode(
          {:person, payload[:trusted_origin], payload[:trusted_origin]["source_message_id"]}
        ),
      "source_message_ids" => [payload[:trusted_origin]["source_message_id"]]
    }
  end

  defp remove_keyboard(f, context, extra \\ %{}) do
    Provider.call_api(f.worker, "telegram", "telegram.remove_reply_keyboard", %{
      "connect_id" => f.connect,
      "tool_context" => context,
      "params" => Map.merge(%{"chat_id" => "123", "text" => "测试键盘已移除。"}, extra)
    })
  end
end
