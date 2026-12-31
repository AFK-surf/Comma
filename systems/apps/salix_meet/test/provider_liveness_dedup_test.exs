defmodule SalixMeet.ProviderLivenessDedupTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixMeet"]

  alias SalixMeet.{
    CommaProvider,
    FeishuProvider,
    LarkProvider,
    SlackProvider,
    Store
  }

  alias SalixStore.{Ids, Keys, S3}

  defmodule ConfigurableDispatch do
    @behaviour SalixMeet.Ports.MeetingDispatch

    @impl true
    def join(payload) do
      if pid = SystemsRuntime.get_env(:salix_meet, :liveness_dedup_test_pid) do
        send(pid, {:dispatch_join, payload})
      end

      :ok
    end

    @impl true
    def send_chat(_), do: :ok

    @impl true
    def session_status(_payload) do
      case SystemsRuntime.get_env(:salix_meet, :liveness_dedup_status, :live) do
        :live -> {:ok, :live}
        :none -> {:ok, :none}
        :unavailable -> {:error, :unavailable}
      end
    end
  end

  defmodule StubDriver do
    def join(doc) do
      if pid = SystemsRuntime.get_env(:salix_meet, :liveness_dedup_test_pid) do
        send(pid, {:driver_join, doc["id"] || doc["meeting_id"]})
      end

      :ok
    end
  end

  defmodule StubCommaChat do
    def personal_settings(_group_id, _user_id), do: {:ok, %{"enabled" => true}}
    def ensure_meeting_task(_group_id, _attrs), do: {:ok, nil}
    def sync_live_status(_group_id, _state, _phase), do: :ok
    def post(_g, _c, _a, key, _t), do: {:ok, %{"message_id" => key}}
  end

  defmodule StubFeishuDirectDelivery do
    @behaviour SalixIM.Ports.FeishuDirectDelivery

    @impl true
    def post_text(_connect, _target, _text, _mentions, operation_ref),
      do: {:ok, %{"message_id" => "om_feishu_ok", "operation_ref" => operation_ref}}

    @impl true
    def post_file(_agent_id, _connect, _target, _path, _blob_ref, operation_ref),
      do: {:ok, %{"message_id" => "om_feishu_file", "operation_ref" => operation_ref}}
  end

  defmodule StubLarkDirectDelivery do
    @behaviour SalixIM.Ports.LarkDirectDelivery

    @impl true
    def post_text(_connect, _target, _text, _mentions, operation_ref),
      do: {:ok, %{"message_id" => "om_lark_ok", "operation_ref" => operation_ref}}

    @impl true
    def post_file(_agent_id, _connect, _target, _path, _blob_ref, operation_ref),
      do: {:ok, %{"message_id" => "om_lark_file", "operation_ref" => operation_ref}}
  end

  defmodule StubSlackPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      body =
        case {conn.request_path,
              SystemsRuntime.get_env(:salix_meet, :liveness_dedup_slack_replies)} do
          {"/api/conversations.replies", replies} when is_list(replies) ->
            %{"ok" => true, "messages" => replies}

          _ ->
            %{"ok" => true, "ts" => "1750000001.000999"}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  setup do
    bandit =
      start_supervised!(
        {Bandit,
         plug: StubSlackPlug,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    slack_base = "http://127.0.0.1:#{port}"

    configs = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_agent, :llm, SalixAgent.LLM.Mock},
      {:salix_meet, :meeting_dispatch_mod, ConfigurableDispatch},
      {:salix_meet, :runtime_driver, StubDriver},
      {:salix_meet, :agent_runtime_mod, SalixMeet.TestAgentRuntime},
      {:salix_meet, :comma_chat_mod, StubCommaChat},
      {:salix_meet, :liveness_dedup_test_pid, self()},
      {:salix_meet, :liveness_dedup_status, :live},
      {:salix_meet, :liveness_dedup_slack_replies, nil},
      {:salix_im, :feishu_direct_delivery_mod, StubFeishuDirectDelivery},
      {:salix_im, :lark_direct_delivery_mod, StubLarkDirectDelivery},
      {:salix_im, :slack_api_base_url, slack_base <> "/api"},
      {:salix_im, :slack_files_base_url, slack_base}
    ]

    old =
      Enum.map(configs, fn {app, key, val} ->
        prev = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, val)
        {app, key, prev}
      end)

    if is_nil(SystemsRuntime.Proc.whereis(SalixStore.S3.Fake)),
      do: start_supervised!(SalixStore.S3.Fake)

    SalixStore.S3.Fake.reset()

    on_exit(fn ->
      Enum.each(old, fn
        {app, key, {:ok, val}} -> SystemsRuntime.put_env(app, key, val)
        {app, key, :error} -> SystemsRuntime.delete_env(app, key)
      end)
    end)

    :ok
  end

  defp seed_group! do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    now = SystemsClock.system_time(:second)

    {:ok, _} =
      S3.put(
        Keys.ctl_group(group_id),
        Jason.encode!(%{
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "name" => "Workspace",
          "created_at" => now,
          "updated_at" => now
        }),
        if_none_match: "*"
      )

    {tenant_id, group_id}
  end

  defp mark_dispatched_with_captions!(meeting_id) do
    now_s = SystemsClock.system_time(:second)
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _doc, _etag} =
      Store.update_state_retrying(meeting_id, fn state ->
        state
        |> Map.put("status", "active")
        |> Map.put("runtime_source", "native_runtime")
        |> Map.put("native_node", "pod-old@10.0.0.1")
        |> Map.put("joined_at", now_s - 60)
        |> Map.put("captions", [
          %{"speaker" => "Alice", "text" => "Recorded line", "timestamp" => now_s - 30}
        ])
        |> Map.put("join_dispatch", %{
          "status" => "dispatched",
          "generation" => "gen-1",
          "claimed_at" => now_ms - 60_000,
          "completed_at" => now_ms - 59_000,
          "attempt_count" => 1
        })
      end)

    :ok
  end

  test "meeting.join tool description documents already_joining, existing_status, and reconciling semantics" do
    {_name, desc, _fun, _wait, _opts} =
      Enum.find(SalixAgent.Tools.Meeting.defs(), fn {name, _, _, _, _} ->
        name == "meeting.join"
      end)

    assert desc =~ "already_joining"
    assert desc =~ "existing_status"
    assert desc =~ "processing"
    assert desc =~ "reconciling"
    assert desc =~ "unavailable"
  end

  test "cross-session hit on undispatched provisioning meeting returns already_joining, not already_in_meeting" do
    {tenant_id, group_id} = seed_group!()
    url = "https://meet.google.com/prv-join-xyz"

    source_a = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "user_id" => "usr-1",
      "conversation_id" => Ids.new_conversation_id(),
      "message_id" => "msg-prov-a",
      "text" => "join #{url}"
    }

    source_b = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "user_id" => "usr-1",
      "conversation_id" => Ids.new_conversation_id(),
      "message_id" => "msg-prov-b",
      "text" => "join #{url}"
    }

    assert {:ok, %{"status" => "joining", "meeting_id" => existing_id}} =
             CommaProvider.join_from_router(source_a, %{"meet_url" => url})

    settle_receive({:driver_join, ^existing_id})

    # Simulate the pre-dispatch provisioning window (dispatching, not yet dispatched).
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _doc, _etag} =
      Store.update_state_retrying(existing_id, fn state ->
        state
        |> Map.put("status", "provisioning")
        |> Map.put("join_dispatch", %{
          "status" => "dispatching",
          "generation" => "gen-prov",
          "claimed_at" => now_ms,
          "attempt_count" => 1
        })
      end)

    # Still provisioning & not dispatched yet: cross-session join must return already_joining.
    assert {:ok,
            %{
              "status" => "already_joining",
              "existing_status" => "provisioning",
              "meeting_id" => ^existing_id,
              "provider" => "comma"
            }} =
             CommaProvider.join_from_router(source_b, %{"meet_url" => url})
  end

  describe "CommaProvider cross-chat and same-chat three-state dedup" do
    test "cross-chat and same-chat distinguish live, unavailable (reconciling), and none (immediate convergence)" do
      {tenant_id, group_id} = seed_group!()
      url = "https://meet.google.com/abc-defg-hij"
      conv_same = Ids.new_conversation_id()
      conv_other = Ids.new_conversation_id()

      same_source = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "user_id" => "usr-1",
        "conversation_id" => conv_same,
        "message_id" => "msg-same-1",
        "text" => "join #{url}"
      }

      other_source = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "user_id" => "usr-1",
        "conversation_id" => conv_other,
        "message_id" => "msg-other-1",
        "text" => "join #{url}"
      }

      assert {:ok, %{"status" => "joining", "meeting_id" => existing_id}} =
               CommaProvider.join_from_router(same_source, %{"meet_url" => url})

      settle_receive({:driver_join, ^existing_id})
      mark_dispatched_with_captions!(existing_id)

      # :live
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :live)

      assert {:ok, %{"status" => "already_in_meeting", "meeting_id" => ^existing_id}} =
               CommaProvider.join_from_router(other_source, %{"meet_url" => url})

      assert {:ok, %{"status" => "already_active", "meeting_id" => ^existing_id}} =
               CommaProvider.join_from_router(same_source, %{"meet_url" => url})

      # :unavailable -> reconciling (cross-chat, join_personal, and same-chat), no new join
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :unavailable)

      assert {:ok,
              %{
                "status" => "reconciling",
                "runtime_liveness" => "unavailable",
                "meeting_id" => ^existing_id,
                "provider" => "comma"
              }} = CommaProvider.join_from_router(other_source, %{"meet_url" => url})

      assert {:ok,
              %{
                "status" => "reconciling",
                "runtime_liveness" => "unavailable",
                "meeting_id" => ^existing_id,
                "provider" => "comma"
              }} = CommaProvider.join_personal(other_source, %{"meet_url" => url})

      assert {:ok,
              %{
                "status" => "reconciling",
                "runtime_liveness" => "unavailable",
                "meeting_id" => ^existing_id,
                "provider" => "comma"
              }} = CommaProvider.join_from_router(same_source, %{"meet_url" => url})

      refute_received {:driver_join, _}

      # :none -> immediately converges existing_id to done and allows same-chat re-join
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :none)

      assert {:ok, %{"status" => "joining", "meeting_id" => new_id}} =
               CommaProvider.join_from_router(
                 Map.put(same_source, "message_id", "msg-same-2"),
                 %{"meet_url" => url}
               )

      assert new_id != existing_id
      assert {:ok, doc, _} = Store.get(existing_id)
      assert doc["state"]["status"] == "done"
    end
  end

  describe "SlackProvider cross-thread and same-thread three-state dedup" do
    test "cross-thread and same-thread distinguish live, unavailable (reconciling), and none" do
      {tenant_id, group_id} = seed_group!()
      url = "https://meet.google.com/abc-defg-hij"
      connect_id = "conn-slack-dedup"
      channel = "C_DEDUP_1"
      thread_ts = "1750000000.000100"

      connect = %{
        "connect_id" => connect_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "team_id" => "T_DEDUP",
        "workspace_id" => "T_DEDUP",
        "bot_token" => "xoxb-dedup",
        "oauth_completed_at" => 1
      }

      same_thread_source = %{
        "connect_id" => connect_id,
        "source_message_id" => "1750000001.000200",
        "text" => "join #{url}",
        "metadata" => %{
          "channel_id" => channel,
          "thread_ts" => thread_ts,
          "message_ts" => "1750000001.000200",
          "user_id" => "U_DEDUP"
        }
      }

      other_thread_source = %{
        "connect_id" => connect_id,
        "source_message_id" => "1750000002.000300",
        "text" => "join #{url}",
        "metadata" => %{
          "channel_id" => channel,
          "thread_ts" => "1750000002.000300",
          "message_ts" => "1750000002.000300",
          "user_id" => "U_DEDUP"
        }
      }

      assert {:ok, %{"status" => "joining", "meeting_id" => existing_id}} =
               SlackProvider.join_from_router(connect, same_thread_source, %{"meet_url" => url})

      settle_receive({:driver_join, ^existing_id})
      mark_dispatched_with_captions!(existing_id)

      # :live
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :live)

      assert {:ok, %{"status" => "already_in_meeting", "meeting_id" => ^existing_id}} =
               SlackProvider.join_from_router(connect, other_thread_source, %{"meet_url" => url})

      assert {:ok, %{"status" => "already_active", "meeting_id" => ^existing_id}} =
               SlackProvider.join_from_router(connect, same_thread_source, %{"meet_url" => url})

      # :unavailable -> reconciling (both cross-thread and same-thread)
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :unavailable)

      assert {:ok,
              %{
                "status" => "reconciling",
                "runtime_liveness" => "unavailable",
                "meeting_id" => ^existing_id,
                "provider" => "slack"
              }} =
               SlackProvider.join_from_router(connect, other_thread_source, %{"meet_url" => url})

      assert {:ok,
              %{
                "status" => "reconciling",
                "runtime_liveness" => "unavailable",
                "meeting_id" => ^existing_id,
                "provider" => "slack"
              }} =
               SlackProvider.join_from_router(connect, same_thread_source, %{"meet_url" => url})

      refute_received {:driver_join, _}

      # :none -> converges existing_id to done; same-thread reports completed, cross-thread joins new
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :none)

      assert {:error, :meeting_thread_already_completed} =
               SlackProvider.join_from_router(connect, same_thread_source, %{"meet_url" => url})

      assert {:ok, doc, _} = Store.get(existing_id)
      assert doc["state"]["status"] == "done"

      assert {:ok, %{"status" => "joining", "meeting_id" => new_id}} =
               SlackProvider.join_from_router(connect, other_thread_source, %{"meet_url" => url})

      assert new_id != existing_id
    end

    test "recover_calendar_thread_owner distinguishes live, unavailable (reconciling), and none" do
      {tenant_id, group_id} = seed_group!()
      connect_id = "conn-slack-cal-recover"
      channel = "C_CAL_RECOVER"
      url = "https://meet.google.com/cal-recv-abc"

      connect = %{
        "connect_id" => connect_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "team_id" => "T_CAL",
        "workspace_id" => "T_CAL",
        "bot_token" => "xoxb-cal",
        "oauth_completed_at" => 1
      }

      seed_cal_meeting = fn suffix, thread_ts ->
        meeting_id = "mtg-cal-recover-#{suffix}"
        now_s = SystemsClock.system_time(:second)
        now_ms = SystemsClock.system_time(:millisecond)

        state = %{
          "meeting_id" => meeting_id,
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "provider" => "slack",
          "connect_id" => connect_id,
          "meet_url" => url,
          "status" => "active",
          "runtime_source" => "native_runtime",
          "native_node" => "pod-old@10.0.0.1",
          "joined_at" => now_s - 60,
          "slack_ref" => %{
            "channel_id" => channel,
            "thread_ts" => thread_ts,
            "team_id" => "T_CAL"
          },
          "captions" => [
            %{"speaker" => "Alice", "text" => "Calendar meeting line", "timestamp" => now_s - 20}
          ],
          "join_dispatch" => %{
            "status" => "dispatched",
            "generation" => "gen-cal-#{suffix}",
            "claimed_at" => now_ms - 60_000,
            "completed_at" => now_ms - 59_000,
            "attempt_count" => 1
          },
          "created_at" => now_s - 120,
          "updated_at" => now_s - 20
        }

        {:ok, _doc, _etag} = Store.create_once(meeting_id, state: state)

        SystemsRuntime.put_env(:salix_meet, :liveness_dedup_slack_replies, [
          %{
            "ts" => thread_ts,
            "text" => "Calendar meeting",
            "metadata" => %{
              "event_payload" => %{
                "kind" => "calendar_root",
                "meeting_id" => meeting_id
              }
            }
          }
        ])

        source = %{
          "connect_id" => connect_id,
          "source_message_id" => "1750000100.#{suffix}",
          "text" => "join #{url}",
          "metadata" => %{
            "channel_id" => channel,
            "thread_ts" => thread_ts,
            "message_ts" => "1750000100.#{suffix}",
            "user_id" => "U_CAL"
          }
        }

        {meeting_id, source}
      end

      # :live -> already_active
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :live)
      {live_id, live_source} = seed_cal_meeting.("live", "1750000010.000100")

      assert {:ok, %{"status" => "already_active", "meeting_id" => ^live_id}} =
               SlackProvider.join_from_router(connect, live_source, %{"meet_url" => url})

      # :unavailable -> reconciling (NOT already_active)
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :unavailable)
      {unavail_id, unavail_source} = seed_cal_meeting.("unavail", "1750000020.000100")

      assert {:ok,
              %{
                "status" => "reconciling",
                "runtime_liveness" => "unavailable",
                "meeting_id" => ^unavail_id,
                "provider" => "slack"
              }} =
               SlackProvider.join_from_router(connect, unavail_source, %{"meet_url" => url})

      # :none -> converges to done and returns :meeting_thread_already_completed
      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :none)
      {none_id, none_source} = seed_cal_meeting.("none", "1750000030.000100")

      assert {:error, :meeting_thread_already_completed} =
               SlackProvider.join_from_router(connect, none_source, %{"meet_url" => url})

      assert {:ok, doc, _} = Store.get(none_id)
      assert doc["state"]["status"] == "done"
    end
  end

  describe "FeishuProvider and LarkProvider symmetric cross-thread and same-thread three-state dedup" do
    for {provider_name, provider_mod} <- [
          {"feishu", FeishuProvider},
          {"lark", LarkProvider}
        ] do
      test "#{provider_name}: cross-thread and same-thread distinguish live, unavailable (reconciling), and none" do
        {tenant_id, group_id} = seed_group!()
        url = "https://meet.google.com/abc-defg-hij"
        connect_id = "conn-#{unquote(provider_name)}-dedup"
        chat_id = "oc_chat_1"
        thread_id = "omt_thread_1"

        connect = %{
          "connect_id" => connect_id,
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "provider" => unquote(provider_name),
          "status" => "connected",
          "app_id" => "cli_dedup",
          "app_secret" => "secret",
          "bot_open_id" => "ou_bot_dedup"
        }

        {:ok, _} =
          S3.put(
            Keys.ctl_im_connect(group_id, connect_id),
            Jason.encode!(connect),
            if_none_match: "*"
          )

        same_thread_source = %{
          "connect_id" => connect_id,
          "source_message_id" => "om_msg_1",
          "text" => "join #{url}",
          "metadata" => %{
            "chat_id" => chat_id,
            "message_thread_id" => thread_id,
            "root_message_id" => "om_root_1",
            "message_id" => "om_msg_1"
          }
        }

        other_thread_source = %{
          "connect_id" => connect_id,
          "source_message_id" => "om_msg_2",
          "text" => "join #{url}",
          "metadata" => %{
            "chat_id" => chat_id,
            "message_thread_id" => "omt_thread_other",
            "root_message_id" => "om_root_other",
            "message_id" => "om_msg_2"
          }
        }

        assert {:ok, %{"status" => "joining", "meeting_id" => existing_id}} =
                 unquote(provider_mod).join_from_router(connect, same_thread_source, %{
                   "meet_url" => url
                 })

        settle_receive({:driver_join, ^existing_id})
        mark_dispatched_with_captions!(existing_id)

        # :live
        SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :live)

        assert {:ok, %{"status" => "already_in_meeting", "meeting_id" => ^existing_id}} =
                 unquote(provider_mod).join_from_router(connect, other_thread_source, %{
                   "meet_url" => url
                 })

        assert {:ok, %{"status" => "already_active", "meeting_id" => ^existing_id}} =
                 unquote(provider_mod).join_from_router(connect, same_thread_source, %{
                   "meet_url" => url
                 })

        # :unavailable -> reconciling (both cross-thread and same-thread)
        SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :unavailable)

        assert {:ok,
                %{
                  "status" => "reconciling",
                  "runtime_liveness" => "unavailable",
                  "meeting_id" => ^existing_id,
                  "provider" => unquote(provider_name)
                }} =
                 unquote(provider_mod).join_from_router(connect, other_thread_source, %{
                   "meet_url" => url
                 })

        assert {:ok,
                %{
                  "status" => "reconciling",
                  "runtime_liveness" => "unavailable",
                  "meeting_id" => ^existing_id,
                  "provider" => unquote(provider_name)
                }} =
                 unquote(provider_mod).join_from_router(connect, same_thread_source, %{
                   "meet_url" => url
                 })

        refute_received {:driver_join, _}

        # :none -> immediately converges existing_id; replaying original message is rejected,
        # while a new message in the same thread joins a fresh meeting.
        SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :none)

        assert {:error, :meeting_thread_already_completed} =
                 unquote(provider_mod).join_from_router(
                   connect,
                   same_thread_source,
                   %{"meet_url" => url}
                 )

        refute_received {:driver_join, _}
        assert {:ok, doc, _} = Store.get(existing_id)
        assert doc["state"]["status"] == "done"

        rejoin_source =
          same_thread_source
          |> Map.put("source_message_id", "om_msg_3")
          |> update_in(["metadata"], &Map.put(&1, "message_id", "om_msg_3"))

        assert {:ok, %{"status" => "joining", "meeting_id" => new_id}} =
                 unquote(provider_mod).join_from_router(
                   connect,
                   rejoin_source,
                   %{"meet_url" => url}
                 )

        assert new_id != existing_id
      end
    end
  end

  describe "processing / left_at draining upload dedup across all four providers" do
    test "Comma, Slack, Feishu, and Lark return status=processing (not already_in_meeting/already_active) while draining upload is live" do
      mark_processing_draining = fn meeting_id ->
        now_s = SystemsClock.system_time(:second)

        {:ok, _doc, _etag} =
          Store.update_state_retrying(meeting_id, fn state ->
            state
            |> Map.put("status", "processing")
            |> Map.put("left_at", now_s - 2)
          end)
      end

      complete_upload = fn meeting_id ->
        now_s = SystemsClock.system_time(:second)

        {:ok, _doc, _etag} =
          Store.update_state_retrying(meeting_id, fn state ->
            state
            |> Map.put("status", "done")
            |> Map.put("updated_at", now_s)
          end)
      end

      SystemsRuntime.put_env(:salix_meet, :liveness_dedup_status, :live)

      # 1. Comma
      {tenant_id, group_id} = seed_group!()
      comma_url = "https://meet.google.com/prc-cmma-aaa"

      comma_same = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "user_id" => "usr-1",
        "conversation_id" => Ids.new_conversation_id(),
        "message_id" => "msg-proc-1",
        "text" => "join #{comma_url}"
      }

      comma_other = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "user_id" => "usr-1",
        "conversation_id" => Ids.new_conversation_id(),
        "message_id" => "msg-proc-2",
        "text" => "join #{comma_url}"
      }

      assert {:ok, %{"status" => "joining", "meeting_id" => comma_id}} =
               CommaProvider.join_from_router(comma_same, %{"meet_url" => comma_url})

      settle_receive({:driver_join, ^comma_id})
      mark_dispatched_with_captions!(comma_id)
      mark_processing_draining.(comma_id)

      assert {:ok,
              %{
                "status" => "processing",
                "existing_status" => "processing",
                "meeting_id" => ^comma_id,
                "provider" => "comma"
              }} = CommaProvider.join_from_router(comma_other, %{"meet_url" => comma_url})

      assert {:ok, %{"status" => "processing", "meeting_id" => ^comma_id, "provider" => "comma"}} =
               CommaProvider.join_from_router(comma_same, %{"meet_url" => comma_url})

      refute_received {:driver_join, _}
      complete_upload.(comma_id)
      assert {:ok, %{"state" => %{"status" => "done"}}, _} = Store.get(comma_id)

      # 2. Slack
      {tenant_id, group_id} = seed_group!()
      slack_url = "https://meet.google.com/prc-slck-bbb"
      slack_connect_id = "conn-slack-proc"

      slack_connect = %{
        "connect_id" => slack_connect_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "team_id" => "T_PROC",
        "workspace_id" => "T_PROC",
        "bot_token" => "xoxb-proc",
        "oauth_completed_at" => 1
      }

      slack_same = %{
        "connect_id" => slack_connect_id,
        "source_message_id" => "1750000201.000100",
        "text" => "join #{slack_url}",
        "metadata" => %{
          "channel_id" => "C_PROC",
          "thread_ts" => "1750000200.000100",
          "message_ts" => "1750000201.000100",
          "user_id" => "U_PROC"
        }
      }

      slack_other = %{
        "connect_id" => slack_connect_id,
        "source_message_id" => "1750000202.000100",
        "text" => "join #{slack_url}",
        "metadata" => %{
          "channel_id" => "C_PROC",
          "thread_ts" => "1750000202.000100",
          "message_ts" => "1750000202.000100",
          "user_id" => "U_PROC"
        }
      }

      assert {:ok, %{"status" => "joining", "meeting_id" => slack_id}} =
               SlackProvider.join_from_router(slack_connect, slack_same, %{
                 "meet_url" => slack_url
               })

      settle_receive({:driver_join, ^slack_id})
      mark_dispatched_with_captions!(slack_id)
      mark_processing_draining.(slack_id)

      assert {:ok,
              %{
                "status" => "processing",
                "existing_status" => "processing",
                "meeting_id" => ^slack_id,
                "provider" => "slack"
              }} =
               SlackProvider.join_from_router(slack_connect, slack_other, %{
                 "meet_url" => slack_url
               })

      assert {:ok, %{"status" => "processing", "meeting_id" => ^slack_id, "provider" => "slack"}} =
               SlackProvider.join_from_router(slack_connect, slack_same, %{
                 "meet_url" => slack_url
               })

      refute_received {:driver_join, _}
      complete_upload.(slack_id)
      assert {:ok, %{"state" => %{"status" => "done"}}, _} = Store.get(slack_id)

      # 3 & 4. Feishu and Lark
      for {provider_name, provider_mod, code} <- [
            {"feishu", FeishuProvider, "prc-fshu-ccc"},
            {"lark", LarkProvider, "prc-lark-ddd"}
          ] do
        {tenant_id, group_id} = seed_group!()
        url = "https://meet.google.com/#{code}"
        connect_id = "conn-#{provider_name}-proc"

        connect = %{
          "connect_id" => connect_id,
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "provider" => provider_name,
          "status" => "connected",
          "app_id" => "cli_proc",
          "app_secret" => "secret",
          "bot_open_id" => "ou_bot_proc"
        }

        {:ok, _} =
          S3.put(
            Keys.ctl_im_connect(group_id, connect_id),
            Jason.encode!(connect),
            if_none_match: "*"
          )

        same_source = %{
          "connect_id" => connect_id,
          "source_message_id" => "om_proc_1",
          "text" => "join #{url}",
          "metadata" => %{
            "chat_id" => "oc_proc_1",
            "message_thread_id" => "omt_proc_1",
            "root_message_id" => "om_proc_root_1",
            "message_id" => "om_proc_1"
          }
        }

        other_source = %{
          "connect_id" => connect_id,
          "source_message_id" => "om_proc_2",
          "text" => "join #{url}",
          "metadata" => %{
            "chat_id" => "oc_proc_1",
            "message_thread_id" => "omt_proc_2",
            "root_message_id" => "om_proc_root_2",
            "message_id" => "om_proc_2"
          }
        }

        assert {:ok, %{"status" => "joining", "meeting_id" => mtg_id}} =
                 provider_mod.join_from_router(connect, same_source, %{"meet_url" => url})

        settle_receive({:driver_join, ^mtg_id})
        mark_dispatched_with_captions!(mtg_id)
        mark_processing_draining.(mtg_id)

        assert {:ok,
                %{
                  "status" => "processing",
                  "existing_status" => "processing",
                  "meeting_id" => ^mtg_id,
                  "provider" => ^provider_name
                }} = provider_mod.join_from_router(connect, other_source, %{"meet_url" => url})

        assert {:ok,
                %{
                  "status" => "processing",
                  "meeting_id" => ^mtg_id,
                  "provider" => ^provider_name
                }} = provider_mod.join_from_router(connect, same_source, %{"meet_url" => url})

        refute_received {:driver_join, _}
        complete_upload.(mtg_id)
        assert {:ok, %{"state" => %{"status" => "done"}}, _} = Store.get(mtg_id)
      end
    end
  end
end
