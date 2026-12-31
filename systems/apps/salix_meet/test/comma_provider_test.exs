defmodule SalixMeet.CommaProviderTest do
  require SystemsRuntime.Proc
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixMeet"]

  alias SalixMeet.{CommaProvider, ProviderDispatcher, RuntimeEvents, Store}
  alias SalixStore.{Keys, S3}

  defmodule RuntimeDriver do
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def join(doc) do
      Agent.update(__MODULE__, &[doc | &1])

      case SystemsRuntime.get_env(:salix_meet, :comma_test_join_result, :ok) do
        fun when is_function(fun, 1) -> fun.(doc)
        other -> other
      end
    end

    def calls, do: Agent.get(__MODULE__, &Enum.reverse/1)
  end

  # The runtime answers configurable session_status for join retry tests.
  defmodule NoSession do
    @behaviour SalixMeet.Ports.MeetingDispatch

    @impl true
    def join(_payload), do: {:error, :not_configured}

    @impl true
    def send_chat(_payload), do: {:error, :not_configured}

    @impl true
    def session_status(_payload),
      do: {:ok, SystemsRuntime.get_env(:salix_meet, :comma_test_session_status, :none)}
  end

  defmodule SecondReadFaultS3 do
    @moduledoc false
    @key :comma_second_read_fault_s3

    def arm(target_key, backend) do
      :persistent_term.put(@key, %{
        key: target_key,
        backend: backend,
        counter: :atomics.new(1, signed: false)
      })
    end

    def disarm do
      :persistent_term.erase(@key)
    end

    def get(key, opts \\ []) do
      case :persistent_term.get(@key, nil) do
        %{key: ^key, backend: backend, counter: counter} ->
          if :atomics.add_get(counter, 1, 1) == 2 do
            {:error, :s3_read_timeout}
          else
            backend.get(key, opts)
          end

        %{backend: backend} ->
          backend.get(key, opts)
      end
    end

    def put(key, body, opts \\ []), do: backend().put(key, body, opts)
    def put_if_absent(key, body, opts \\ []), do: backend().put_if_absent(key, body, opts)
    def cas_put(key, body, etag, opts \\ []), do: backend().cas_put(key, body, etag, opts)
    def delete(key, opts \\ []), do: backend().delete(key, opts)
    def list(prefix, opts \\ []), do: backend().list(prefix, opts)

    defp backend, do: :persistent_term.get(@key).backend
  end

  defmodule Chat do
    use Agent

    def start_link(_ \\ []) do
      Agent.start_link(
        fn -> %{posts: [], live_statuses: [], channel_replies: []} end,
        name: __MODULE__
      )
    end

    def post(group_id, conversation_id, agent_id, key, text) do
      case SystemsRuntime.get_env(:salix_meet, :comma_test_post_hook) do
        fun when is_function(fun, 2) -> fun.(key, text)
        _ -> :ok
      end

      Agent.update(__MODULE__, fn state ->
        if Enum.any?(state.posts, &(&1.key == key)) do
          state
        else
          entry = %{
            group: group_id,
            conversation: conversation_id,
            agent: agent_id,
            key: key,
            text: text
          }

          %{state | posts: state.posts ++ [entry]}
        end
      end)

      {:ok, %{"message_id" => key}}
    end

    def personal_settings(_group_id, _user_id) do
      SystemsRuntime.get_env(
        :salix_meet,
        :comma_test_personal_settings,
        {:ok, %{"enabled" => true}}
      )
    end

    def ensure_meeting_task(_group_id, _attrs) do
      {:ok, SystemsRuntime.get_env(:salix_meet, :comma_test_task_id)}
    end

    def sync_live_status(group_id, state, phase) do
      Agent.update(__MODULE__, fn st ->
        %{
          st
          | live_statuses:
              st.live_statuses ++
                [%{group: group_id, meeting_id: state["meeting_id"], phase: phase}]
        }
      end)

      :ok
    end

    def post_channel_reply(group_id, channel_origin, agent_id, kind, text) do
      Agent.update(__MODULE__, fn st ->
        %{
          st
          | channel_replies:
              st.channel_replies ++
                [
                  %{
                    group: group_id,
                    channel_origin: channel_origin,
                    agent_id: agent_id,
                    kind: kind,
                    text: text
                  }
                ]
        }
      end)

      {:ok, %{"sent" => true}}
    end

    def publish_artifacts(meeting_id, state, artifacts) do
      case SystemsRuntime.get_env(:salix_meet, :comma_test_publish_artifacts_result, {:ok, []}) do
        fun when is_function(fun, 3) -> fun.(meeting_id, state, artifacts)
        other -> other
      end
    end

    def posts, do: Agent.get(__MODULE__, & &1.posts)
    def texts, do: Enum.map(posts(), & &1.text)
    def live_statuses, do: Agent.get(__MODULE__, & &1.live_statuses)
    def channel_replies, do: Agent.get(__MODULE__, & &1.channel_replies)
  end

  setup do
    envs = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_agent, :llm, SalixAgent.LLM.Mock},
      {:salix_meet, :runtime_driver, RuntimeDriver},
      {:salix_meet, :comma_test_join_result, :ok},
      {:salix_meet, :comma_test_personal_settings, {:ok, %{"enabled" => true}}},
      {:salix_meet, :meeting_dispatch_mod, NoSession},
      {:salix_meet, :agent_runtime_mod, SalixMeet.TestAgentRuntime},
      {:salix_meet, :comma_chat_mod, Chat},
      {:salix_meet, :meeting_status_notifier_mod, ProviderDispatcher}
    ]

    previous =
      Enum.map(envs, fn {app, key, value} ->
        old = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end)

    on_exit(fn ->
      Enum.each(previous, fn
        {app, key, {:ok, value}} -> SystemsRuntime.put_env(app, key, value)
        {app, key, :error} -> SystemsRuntime.delete_env(app, key)
      end)
    end)

    if is_nil(SystemsRuntime.Proc.whereis(SalixStore.S3.Fake)),
      do: start_supervised!(SalixStore.S3.Fake)

    SalixStore.S3.Fake.reset()
    :ok = SalixStore.MeetingGroupProjections.mark_ready(%{"mode" => "test"})
    :ok = SalixStore.MeetingGroupProjectionReadiness.refresh()
    start_supervised!(RuntimeDriver)
    start_supervised!(Chat)

    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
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

    source = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "conversation_id" => SalixStore.Ids.new_conversation_id(),
      "message_id" => "msg-1",
      "user_id" => "usr_sender",
      "agent_id" => "agent-router",
      "language" => "zh-CN",
      "text" => "帮我参加这个会 https://meet.google.com/abc-defg-hij"
    }

    %{source: source}
  end

  test "one message makes one guest join and its status speaks in the sender's language",
       %{source: source} do
    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn -> length(RuntimeDriver.calls()) == 1 end)

    assert {:ok, %{"status" => "already_active"}} = CommaProvider.join_from_router(source, %{})

    assert [join] = RuntimeDriver.calls()
    assert join["id"] == meeting_id
    assert join["state"]["meet_url"] == "https://meet.google.com/abc-defg-hij"
    assert join["state"]["runtime_policy"]["join_as"] == "guest"
    assert join["state"]["comma_ref"]["conversation_id"] == source["conversation_id"]

    assert [%{agent: "agent-router", text: "正在以访客身份加入 Google Meet…"} = joining] =
             Chat.posts()

    assert joining.conversation == source["conversation_id"]
  end

  test "join_from_router returns immediately while RuntimeDriver.join is blocked on a barrier",
       %{source: source} do
    test_pid = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_meet, :comma_test_join_result, fn doc ->
      SystemsRuntime.Proc.send(test_pid, {:join_blocked, SystemsRuntime.Proc.self(), doc["id"]})

      SystemsRuntime.Proc.receive do
        :release -> :ok
      end
    end)

    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    settle_receive({:join_blocked, worker_pid, ^meeting_id})
    SystemsRuntime.Proc.send(worker_pid, :release)

    assert settle_until(fn ->
             case Store.get(meeting_id) do
               {:ok, %{"state" => %{"join_dispatch" => %{"status" => "dispatched"}}}, _} -> true
               _ -> false
             end
           end)
  end

  test "a later message with the same Meet reuses the running meeting until it ends",
       %{source: source} do
    {:ok, %{"meeting_id" => first}} = CommaProvider.join_from_router(source, %{})
    assert settle_until(fn -> length(RuntimeDriver.calls()) == 1 end)

    again = %{
      source
      | "message_id" => "msg-2",
        "text" => "进去了吗 https://meet.google.com/abc-defg-hij?authuser=0"
    }

    assert {:ok, %{"meeting_id" => ^first, "status" => "already_active"}} =
             CommaProvider.join_from_router(again, %{})

    elsewhere_same = %{again | "conversation_id" => SalixStore.Ids.new_conversation_id()}

    assert {:ok,
            %{"meeting_id" => ^first, "status" => "already_in_meeting", "provider" => "comma"}} =
             CommaProvider.join_from_router(elsewhere_same, %{})

    assert length(RuntimeDriver.calls()) == 1
    assert length(Chat.posts()) == 1

    elsewhere_other = %{
      elsewhere_same
      | "text" => "join https://meet.google.com/xyz-abcd-efg"
    }

    assert {:ok, %{"meeting_id" => other, "status" => "joining"}} =
             CommaProvider.join_from_router(elsewhere_other, %{})

    assert other != first
    assert settle_until(fn -> length(RuntimeDriver.calls()) == 2 end)
    assert length(Chat.posts()) == 2

    runtime_status(first, %{"status" => "left"}, "left-1")
    {:ok, _, _} = Store.update_state_retrying(first, &Map.put(&1, "status", "done"))

    assert {:ok, %{"meeting_id" => next, "status" => "joining"}} =
             CommaProvider.join_from_router(again, %{})

    assert next not in [first, other]
  end

  test "a later message retries a join the runtime refused instead of reusing the stuck meeting",
       %{source: source} do
    SystemsRuntime.put_env(:salix_meet, :comma_test_join_result, {:error, :runtime_busy})

    assert {:ok, %{"meeting_id" => first, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             case Store.get(first) do
               {:ok, %{"state" => %{"status" => "failed"}}, _} -> true
               _ -> false
             end
           end)

    assert [%{"id" => ^first}] = RuntimeDriver.calls()

    SystemsRuntime.put_env(:salix_meet, :comma_test_join_result, :ok)
    again = %{source | "message_id" => "msg-2"}

    assert {:ok, %{"meeting_id" => second, "status" => "joining"}} =
             CommaProvider.join_from_router(again, %{})

    refute second == first

    assert settle_until(fn ->
             case Store.get(second) do
               {:ok, %{"state" => %{"join_dispatch" => %{"status" => "dispatched"}}}, _} -> true
               _ -> false
             end
           end)

    assert [%{"id" => ^first}, %{"id" => ^second}] = RuntimeDriver.calls()

    assert {:ok, %{"status" => "already_active"}} = CommaProvider.join_from_router(again, %{})
    assert length(RuntimeDriver.calls()) == 2
  end

  test "a link is found whatever its case", %{source: source} do
    upper = %{source | "text" => "join HTTPS://MEET.GOOGLE.COM/ABC-DEFG-HIJ please"}
    assert {:ok, %{"meeting_id" => first}} = CommaProvider.join_from_router(upper, %{})

    lower = %{source | "message_id" => "msg-2"}

    assert {:ok, %{"meeting_id" => ^first, "status" => "already_active"}} =
             CommaProvider.join_from_router(lower, %{})
  end

  test "the chat shows waiting, joined and the reason the runtime reports", %{source: source} do
    {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             Enum.any?(Chat.posts(), &(&1.key == "meeting:#{meeting_id}:joining"))
           end)

    for {status, n} <- Enum.with_index(~w(waiting_room in_meeting in_meeting)) do
      runtime_status(meeting_id, %{"status" => status}, "s-#{n}")
    end

    runtime_status(
      meeting_id,
      %{"status" => "error", "reason_code" => "removed_from_meeting"},
      "s-err"
    )

    assert tl(Chat.texts()) == ["等待主持人批准入会。", "已加入会议。", "已被移出会议。"]
    assert {:ok, %{"state" => %{"status" => "failed"}}, _} = Store.get(meeting_id)
  end

  test "the Router joins an explicit valid meet_url even if absent from message text, and requires disambiguation when omitted",
       %{source: source} do
    first = "https://meet.google.com/abc-defg-hij"
    second = "https://meet.google.com/xyz-abcd-efg"
    explicit = "https://meet.google.com/aaa-bbbb-ccc"
    source = %{source | "text" => "#{first} or #{second}"}

    assert {:error, :ambiguous_meet_urls} = CommaProvider.join_from_router(source, %{})

    assert {:error, :invalid_meet_url} =
             CommaProvider.join_from_router(source, %{
               "meet_url" => "https://evil-meet.google.com/aaa-bbbb-ccc"
             })

    assert RuntimeDriver.calls() == []
    assert Chat.posts() == []

    assert {:ok, _} = CommaProvider.join_from_router(source, %{"meet_url" => explicit})
    assert settle_until(fn -> length(RuntimeDriver.calls()) == 1 end)
    assert [%{"state" => %{"meet_url" => ^explicit}}] = RuntimeDriver.calls()
  end

  test "without a meeting runtime the Router gets the reason and nothing joins",
       %{source: source} do
    SystemsRuntime.delete_env(:salix_meet, :runtime_driver)

    assert {:error, :meeting_runtime_not_configured} =
             CommaProvider.join_from_router(source, %{})

    assert {:ok, []} = Store.list()
    assert Chat.posts() == []
  end

  test "the finished meeting's notes go back to the original chat", %{source: source} do
    {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             Enum.any?(Chat.posts(), &(&1.key == "meeting:#{meeting_id}:joining"))
           end)

    {:ok, _, _} =
      Store.update_state_retrying(meeting_id, fn state ->
        Map.merge(state, %{
          "status" => "done",
          "summary" => %{
            "title" => "周会",
            "key_points" => ["发布推迟到周五"],
            "action_items" => [
              %{"description" => "更新发布计划", "owner" => "Alice", "deadline" => "周四"}
            ]
          }
        })
      end)

    {:ok, _state, _etag, claim} = Store.claim_delivery(meeting_id, "test")
    payload = %{"meeting_id" => meeting_id, "kind" => "summary", "delivery_claim" => claim}

    assert {:ok, %{"published" => true}} = ProviderDispatcher.publish(%{}, payload)

    notes = Chat.texts() |> List.last()
    assert notes =~ "### 会议纪要：周会"
    assert notes =~ "- 发布推迟到周五"
    assert notes =~ "- 更新发布计划; 负责人: Alice; 截止: 周四"
    assert length(Chat.posts()) == 2

    assert {:ok, %{"state" => %{"delivery" => %{"status" => "published"}}}, _} =
             Store.get(meeting_id)
  end

  test "router join falls back to recent_user_texts when the current message has no link",
       %{source: source} do
    url = "https://meet.google.com/rec-entx-msg"

    follow_up =
      source
      |> Map.put("text", "帮我加入刚才发的那场会议")
      |> Map.put("recent_user_texts", ["待会开会链接 #{url}"])

    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(follow_up, %{})

    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["meet_url"] == url
  end

  test "join_personal validates meet_url, applies custom bot_name, and stays idempotent on client_request_id",
       %{source: source} do
    assert {:error, :invalid_meet_url} =
             CommaProvider.join_personal(source, %{"meet_url" => "https://example.com/not-meet"})

    url = "https://meet.google.com/per-sona-lbt"

    params = %{
      "meet_url" => url,
      "title" => "Design Sync",
      "bot_name" => "Lin's Comma",
      "caption_language" => "en-US",
      "retain_audio" => false,
      "client_request_id" => "req-123"
    }

    assert {:ok,
            %{"meeting_id" => meeting_id, "status" => "joining", "bot_name" => "Lin's Comma"}} =
             CommaProvider.join_personal(Map.put(source, "conversation_id", ""), params)

    assert settle_until(fn -> length(RuntimeDriver.calls()) == 1 end)

    assert {:ok, %{"state" => state}, _} = Store.get(meeting_id)
    assert state["bot_name"] == "Lin's Comma"
    assert state["caption_language"] == "en-US"
    assert state["retain_audio"] == false

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "already_in_meeting"}} =
             CommaProvider.join_personal(Map.put(source, "conversation_id", ""), params)
  end

  test "router chat accepts scheme-less meet links, matches query-normalized meet_url, and rejects lookalike hosts",
       %{source: source} do
    lookalike = %{source | "text" => "evil-meet.google.com/abc-defg-hij"}

    assert {:error, :missing_meet_url} =
             CommaProvider.join_from_router(lookalike, %{})

    bare = %{source | "text" => "meet.google.com/bar-elin-kxy"}

    assert {:ok, %{"meeting_id" => bare_id, "status" => "joining"}} =
             CommaProvider.join_from_router(bare, %{})

    assert {:ok, %{"state" => %{"meet_url" => "https://meet.google.com/bar-elin-kxy"}}, _} =
             Store.get(bare_id)

    with_query = %{
      source
      | "message_id" => "msg-query",
        "text" => "帮我进 https://meet.google.com/qry-norm-xyz?hs=224"
    }

    assert {:ok, %{"meeting_id" => query_id, "status" => "joining"}} =
             CommaProvider.join_from_router(with_query, %{
               "meet_url" => "https://meet.google.com/qry-norm-xyz"
             })

    assert {:ok, %{"state" => query_state}, _} = Store.get(query_id)
    assert query_state["meet_url"] == "https://meet.google.com/qry-norm-xyz?hs=224"
  end

  test "router chat joining status includes inline conversation_ref block when a Meeting Task is created",
       %{source: source} do
    prev = SystemsRuntime.get_env(:salix_meet, :comma_test_task_id)
    SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, "cnv1_meeting_task_99")

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, prev),
        else: SystemsRuntime.delete_env(:salix_meet, :comma_test_task_id)
    end)

    assert {:ok, %{"task_id" => "cnv1_meeting_task_99"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             Enum.any?(Chat.posts(), &(&1.conversation == source["conversation_id"]))
           end)

    origin_post = Enum.find(Chat.posts(), &(&1.conversation == source["conversation_id"]))

    assert [
             %{"type" => "text", "text" => _},
             %{
               "type" => "conversation_ref",
               "conversation_id" => "cnv1_meeting_task_99",
               "kind" => "agent_task",
               "presentation" => "inline"
             }
           ] = origin_post.text
  end

  test "a failed join tells the Meeting Task to send the link in Home chat, where a join can start",
       %{source: source} do
    prev = SystemsRuntime.get_env(:salix_meet, :comma_test_task_id)
    SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, "cnv1_meeting_task_7")

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, prev),
        else: SystemsRuntime.delete_env(:salix_meet, :comma_test_task_id)
    end)

    {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(source, %{})
    runtime_status(meeting_id, %{"status" => "error", "message" => "boom"}, "s-err")

    error_key = "meeting:#{meeting_id}:status:error"
    posts = Map.new(Chat.posts(), &{&1.key, &1})

    assert posts[error_key].conversation == source["conversation_id"]
    assert posts[error_key].text == "无法加入会议。请重新发送会议链接再试。"
    assert posts[error_key <> ":task"].conversation == "cnv1_meeting_task_7"
    assert posts[error_key <> ":task"].text == "无法加入会议。请在主页聊天重新发送会议链接再试。"
  end

  test "a guest join that Meet refused is named in chat and in the Meeting Task",
       %{source: source} do
    prev = SystemsRuntime.get_env(:salix_meet, :comma_test_task_id)
    SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, "cnv1_meeting_task_8")

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, prev),
        else: SystemsRuntime.delete_env(:salix_meet, :comma_test_task_id)
    end)

    {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(source, %{})

    runtime_status(
      meeting_id,
      %{
        "status" => "error",
        "reason_code" => "meet-rejected",
        "message" => "This meeting can't be joined as a guest."
      },
      "s-err"
    )

    error_key = "meeting:#{meeting_id}:status:error"
    posts = Map.new(Chat.posts(), &{&1.key, &1})

    assert posts[error_key].text == "Google Meet 拒绝访客加入。"
    assert posts[error_key <> ":task"].text == "Google Meet 拒绝访客加入。"
  end

  test "router join gates Telegram/Signal on opt-in while preserving legacy Comma chat fallback",
       %{source: source} do
    tg_source =
      source
      |> Map.put("conversation_id", "")
      |> Map.put("channel_origin", %{
        "provider" => "telegram",
        "connect_id" => "cnt_tg_gate",
        "chat_id" => "777002",
        "message_id" => "11"
      })

    SystemsRuntime.put_env(
      :salix_meet,
      :comma_test_personal_settings,
      {:ok, %{"enabled" => false}}
    )

    assert {:error, :personal_meeting_bot_disabled} =
             CommaProvider.join_from_router(tg_source, %{})

    SystemsRuntime.put_env(:salix_meet, :comma_test_personal_settings, :none)

    assert {:error, :personal_meeting_not_supported} =
             CommaProvider.join_from_router(tg_source, %{})

    SystemsRuntime.put_env(:salix_meet, :comma_test_personal_settings, {:error, :unavailable})

    assert {:error, :personal_meeting_settings_unavailable} =
             CommaProvider.join_from_router(source, %{})

    assert RuntimeDriver.calls() == []

    # When opted out on Comma user_chat, falls back to legacy path without LiveStatus or Task.
    SystemsRuntime.put_env(
      :salix_meet,
      :comma_test_personal_settings,
      {:ok, %{"enabled" => false}}
    )

    assert {:ok, %{"status" => "joining"} = legacy} = CommaProvider.join_from_router(source, %{})
    refute Map.has_key?(legacy, "task_id")
    assert Chat.live_statuses() == []
  end

  test "concurrency cap scales past 25 historical meetings, excludes processing, and enforces active cap",
       %{source: source} do
    group_id = source["group_id"]
    now = SystemsClock.system_time(:second)

    # Seed 30 historical done meetings plus 1 post-call processing meeting (already left_at).
    for idx <- 1..30 do
      id = "mtg-hist-#{String.pad_leading(Integer.to_string(idx), 2, "0")}"

      {:ok, _, _} =
        Store.create_once(id,
          state: %{
            "tenant_id" => source["tenant_id"],
            "group_id" => group_id,
            "provider" => "comma",
            "meet_url" => "https://meet.google.com/aaa-bbbb-ccc",
            "title" => "History #{idx}",
            "status" => "done",
            "start_at" => now - 3600 + idx,
            "updated_at" => now - 3600 + idx
          }
        )
    end

    {:ok, _, _} =
      Store.create_once("mtg-processing-1",
        state: %{
          "tenant_id" => source["tenant_id"],
          "group_id" => group_id,
          "provider" => "comma",
          "meet_url" => "https://meet.google.com/pro-cess-ing",
          "title" => "Wrapping Up",
          "status" => "processing",
          "left_at" => now - 5,
          "start_at" => now - 120,
          "updated_at" => now - 5
        }
      )

    # Inside an Ecto SQL sandbox transaction, NOW() is frozen at transaction start;
    # backdate seeded projection rows so ORDER BY inserted_at DESC reflects real history.
    SalixStore.Repo.query!(
      "UPDATE meeting_group_projections SET inserted_at = NOW() - INTERVAL '1 hour' WHERE group_id = $1 AND meeting_id LIKE 'mtg-hist-%'",
      [group_id]
    )

    SalixStore.Repo.query!(
      "UPDATE meeting_group_projections SET inserted_at = NOW() - INTERVAL '2 minutes' WHERE group_id = $1 AND meeting_id = 'mtg-processing-1'",
      [group_id]
    )

    # Back-to-back join succeeds with max_concurrency = 1 because done + processing are not in-call.
    assert {:ok, %{"meeting_id" => active_id, "status" => "joining"}} =
             CommaProvider.join_personal(Map.put(source, "conversation_id", ""), %{
               "meet_url" => "https://meet.google.com/act-ivem-eet",
               "max_concurrency" => 1,
               "client_request_id" => "req-active-1"
             })

    # waiting_room join_phase is projected as status = "waiting_room".
    runtime_status(active_id, %{"status" => "waiting_room"}, "wr-1")

    assert {:ok, %{"meetings" => listed}} =
             SalixMeet.list_recent_group_meetings(group_id, limit: 5)

    assert Enum.any?(listed, &(&1["meeting_id"] == active_id and &1["status"] == "waiting_room"))

    # A second different meeting hits the concurrency cap while the first is in waiting_room.
    assert {:error, :personal_meeting_concurrency_limit} =
             CommaProvider.join_personal(Map.put(source, "conversation_id", ""), %{
               "meet_url" => "https://meet.google.com/sec-ondm-eet",
               "max_concurrency" => 1,
               "client_request_id" => "req-active-2"
             })
  end

  test "direct UI join failure marks meeting failed and ends LiveStatus so retry works cleanly",
       %{source: source} do
    SystemsRuntime.put_env(:salix_meet, :comma_test_join_result, {:error, :runtime_busy})
    direct_source = Map.put(source, "conversation_id", "")

    assert {:ok, %{"meeting_id" => failed_id, "status" => "joining"}} =
             CommaProvider.join_personal(direct_source, %{
               "meet_url" => "https://meet.google.com/ret-ryme-now",
               "client_request_id" => "req-fail-1"
             })

    assert settle_until(fn ->
             case Store.get(failed_id) do
               {:ok, %{"state" => %{"status" => "failed"}}, _} ->
                 Enum.any?(Chat.live_statuses(), &(&1.phase == "failed"))

               _ ->
                 false
             end
           end)

    SystemsRuntime.put_env(:salix_meet, :comma_test_join_result, :ok)

    assert {:ok, %{"status" => "joining"}} =
             CommaProvider.join_personal(direct_source, %{
               "meet_url" => "https://meet.google.com/ret-ryme-now",
               "client_request_id" => "req-fail-2"
             })
  end

  test "list_recent_group_meetings projects allowlisted errors and watchdog runtime_lost without leaking raw error",
       %{source: source} do
    group_id = source["group_id"]
    direct_source = Map.put(source, "conversation_id", "")

    assert {:ok, %{"meeting_id" => rejected_id}} =
             CommaProvider.join_personal(direct_source, %{
               "meet_url" => "https://meet.google.com/err-reje-cta",
               "client_request_id" => "req-err-1"
             })

    {:ok, _, _} =
      Store.update_state_retrying(rejected_id, fn state ->
        Map.merge(state, %{
          "status" => "failed",
          "error" => "Google Meet refused to let the assistant join."
        })
      end)

    assert {:ok, %{"meeting_id" => lost_id}} =
             CommaProvider.join_personal(direct_source, %{
               "meet_url" => "https://meet.google.com/err-lost-rtb",
               "client_request_id" => "req-err-2"
             })

    {:ok, _, _} =
      Store.update_state_retrying(lost_id, fn state ->
        Map.merge(state, %{
          "status" => "failed",
          "watchdog" => %{"reason" => "runtime_lost"}
        })
      end)

    assert {:ok, %{"meeting_id" => secret_id}} =
             CommaProvider.join_personal(direct_source, %{
               "meet_url" => "https://meet.google.com/err-secr-etc",
               "client_request_id" => "req-err-3"
             })

    {:ok, _, _} =
      Store.update_state_retrying(secret_id, fn state ->
        Map.merge(state, %{
          "status" => "failed",
          "error" => "internal-secret-token"
        })
      end)

    assert {:ok, %{"meetings" => listed}} =
             SalixMeet.list_recent_group_meetings(group_id, limit: 10)

    rejected = Enum.find(listed, &(&1["meeting_id"] == rejected_id))
    assert rejected["reason_code"] == nil
    refute Map.has_key?(rejected, "error")
    assert rejected["error_reason"] == "meet-rejected"

    lost = Enum.find(listed, &(&1["meeting_id"] == lost_id))
    assert lost["reason_code"] == nil
    refute Map.has_key?(lost, "error")
    assert lost["error_reason"] == "runtime_lost"

    secret = Enum.find(listed, &(&1["meeting_id"] == secret_id))
    refute Map.has_key?(secret, "error")
    assert secret["error_reason"] == nil
  end

  test "telegram channel mirror chunks notes above 4000 chars and skips duplicate publishes",
       %{source: source} do
    tg_source =
      source
      |> Map.put("conversation_id", "")
      |> Map.put("channel_origin", %{
        "provider" => "telegram",
        "connect_id" => "cnt_tg_chunk",
        "chat_id" => "777001",
        "message_id" => "10"
      })

    assert {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(tg_source, %{})
    long_points = for i <- 1..140, do: "Key discussion item #{i}: " <> String.duplicate("x", 40)

    {:ok, _, _} =
      Store.update_state_retrying(meeting_id, fn state ->
        Map.merge(state, %{
          "status" => "done",
          "summary" => %{
            "title" => "Long Sync",
            "key_points" => long_points,
            "action_items" => []
          }
        })
      end)

    {:ok, _state, _etag, claim} = Store.claim_delivery(meeting_id, "test")
    payload = %{"meeting_id" => meeting_id, "kind" => "summary", "delivery_claim" => claim}
    assert {:ok, %{"published" => true}} = ProviderDispatcher.publish(%{}, payload)

    note_replies =
      Chat.channel_replies()
      |> Enum.reject(&(&1.kind == :joining))

    assert length(note_replies) >= 2
    assert Enum.all?(note_replies, &(String.length(&1.text) <= 4_000))

    # Re-running publish with the consumed claim is fenced and never duplicates Telegram replies.
    count_before = length(Chat.channel_replies())
    assert {:error, :fenced} = ProviderDispatcher.publish(%{}, payload)
    assert {:error, :not_claimable} = Store.claim_delivery(meeting_id, "test-retry")
    assert length(Chat.channel_replies()) == count_before
  end

  test "post_notes propagates transient publish_artifacts error without checkpointing comma_notes and succeeds on retry",
       %{source: source} do
    prev_task_id = SystemsRuntime.fetch_env(:salix_meet, :comma_test_task_id)
    prev_pub = SystemsRuntime.fetch_env(:salix_meet, :comma_test_publish_artifacts_result)

    on_exit(fn ->
      case prev_task_id do
        {:ok, v} -> SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, v)
        :error -> SystemsRuntime.delete_env(:salix_meet, :comma_test_task_id)
      end

      case prev_pub do
        {:ok, v} -> SystemsRuntime.put_env(:salix_meet, :comma_test_publish_artifacts_result, v)
        :error -> SystemsRuntime.delete_env(:salix_meet, :comma_test_publish_artifacts_result)
      end
    end)

    task_id = SalixStore.Ids.new_conversation_id()
    SystemsRuntime.put_env(:salix_meet, :comma_test_task_id, task_id)

    assert {:ok, %{"meeting_id" => meeting_id}} = CommaProvider.join_from_router(source, %{})

    {:ok, _, _} =
      Store.update_state_retrying(meeting_id, fn state ->
        Map.merge(state, %{
          "status" => "done",
          "comma_ref" => Map.put(state["comma_ref"] || %{}, "task_conversation_id", task_id),
          "summary" => %{
            "title" => "Retryable Notes",
            "key_points" => ["Point 1"],
            "action_items" => []
          }
        })
      end)

    # First attempt: transient publish_artifacts error -> must NOT checkpoint comma_notes.
    SystemsRuntime.put_env(
      :salix_meet,
      :comma_test_publish_artifacts_result,
      {:error, :s3_unavailable}
    )

    {:ok, _state, _etag, claim} = Store.claim_delivery(meeting_id, "test-fail")
    payload = %{"meeting_id" => meeting_id, "kind" => "summary", "delivery_claim" => claim}
    assert {:error, :s3_unavailable} = ProviderDispatcher.publish(%{}, payload)

    assert {:ok, %{"state" => state_after_fail}, _} = Store.get(meeting_id)
    refute Map.has_key?(state_after_fail["delivery"] || %{}, "comma_notes")

    # Second attempt: recovery -> succeeds and checkpoints comma_notes = "sent".
    SystemsRuntime.put_env(
      :salix_meet,
      :comma_test_publish_artifacts_result,
      {:ok, [%{"type" => "file", "path" => "/artifacts/meetings/x.ogg", "file_name" => "x.ogg"}]}
    )

    assert {:ok, %{"published" => true}} = ProviderDispatcher.publish(%{}, payload)

    assert {:ok,
            %{"state" => %{"delivery" => %{"comma_notes" => "sent", "status" => "published"}}}, _} =
             Store.get(meeting_id)
  end

  test "P1-5: join_from_router returns immediately even when CommaChat.post start notice blocks",
       %{source: source} do
    test_pid = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_meet, :comma_test_post_hook, fn key, _text ->
      if String.ends_with?(key, ":joining") do
        SystemsRuntime.Proc.send(test_pid, {:joining_post_entered, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :release_joining_post -> :ok
        end
      else
        :ok
      end
    end)

    on_exit(fn -> SystemsRuntime.delete_env(:salix_meet, :comma_test_post_hook) end)

    # Must return immediately without waiting for CommaChat.post!
    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    settle_receive({:joining_post_entered, worker_pid})

    SystemsRuntime.Proc.send(worker_pid, :release_joining_post)

    assert settle_until(fn ->
             Enum.any?(Chat.posts(), &(&1.key == "meeting:#{meeting_id}:joining"))
           end)
  end

  test "P1-5 & P1-6: pending_immediate_join dedupes Google Meet before JoinDispatch runs and start notice is async",
       %{source: source} do
    assert {:ok, _doc, _etag} =
             Store.create_once("mtg-pending-dedup",
               state: %{
                 "provider" => "comma",
                 "tenant_id" => source["tenant_id"],
                 "group_id" => source["group_id"],
                 "meet_url" => "https://meet.google.com/abc-defg-hij",
                 "status" => "provisioning",
                 "pending_immediate_join" => true
               }
             )

    # Even before JoinDispatch claims the outbox, find_active_google_meet dedupes it.
    assert {:ok, "mtg-pending-dedup", _state} =
             Store.find_active_google_meet(
               source["group_id"],
               "https://meet.google.com/abc-defg-hij"
             )

    # Another conversation trying to join the same pending Google Meet immediately gets already_joining.
    other_source =
      source
      |> Map.put("conversation_id", SalixStore.Ids.new_conversation_id())
      |> Map.put("message_id", "msg-other-chat")

    assert {:ok,
            %{
              "status" => "already_joining",
              "existing_status" => "provisioning",
              "meeting_id" => "mtg-pending-dedup"
            }} =
             CommaProvider.join_from_router(other_source, %{})
  end

  test "P1-6: rejoin retries a Store.join_retry_candidate? meeting", %{source: source} do
    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             case Store.get(meeting_id) do
               {:ok, %{"state" => state}, _} ->
                 get_in(state, ["join_dispatch", "status"]) == "dispatched"

               _ ->
                 false
             end
           end)

    # Simulate a failed join_dispatch that is a retry candidate.
    assert {:ok, _doc, _etag} =
             Store.update_state_retrying(meeting_id, fn state ->
               state
               |> Map.put("status", "provisioning")
               |> Map.put("join_dispatch", %{
                 "status" => "failed",
                 "attempt_count" => 1,
                 "completed_at" => SystemsClock.system_time(:millisecond) - 10_000,
                 "last_error" => ":transient"
               })
               |> Map.delete("pending_immediate_join")
             end)

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "already_active"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             case Store.get(meeting_id) do
               {:ok, %{"state" => state}, _} ->
                 state["pending_immediate_join"] == true or
                   get_in(state, ["join_dispatch", "status"]) == "dispatched"

               _ ->
                 false
             end
           end)
  end

  test "Round 3 #4: aged dispatched join_retry_candidate converges on :live and re-dispatches once on :none",
       %{source: source} do
    on_exit(fn -> SystemsRuntime.delete_env(:salix_meet, :comma_test_session_status) end)

    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             case Store.get(meeting_id) do
               {:ok, %{"state" => state}, _} ->
                 get_in(state, ["join_dispatch", "status"]) == "dispatched" and
                   not Map.has_key?(state, "pending_immediate_join")

               _ ->
                 false
             end
           end)

    initial_calls = length(RuntimeDriver.calls())
    stale_ms = SystemsClock.system_time(:millisecond) - 180_000

    # Make it an aged dispatched retry candidate (no joined_at, >120s).
    assert {:ok, _doc, _etag} =
             Store.update_state_retrying(meeting_id, fn state ->
               state
               |> Map.put("status", "joining")
               |> Map.delete("joined_at")
               |> Map.put("join_dispatch", %{
                 "status" => "dispatched",
                 "attempt_count" => 1,
                 "completed_at" => stale_ms,
                 "claimed_at" => stale_ms
               })
             end)

    # Case A: session_status == :live -> converges without re-dispatching RuntimeDriver.join.
    SystemsRuntime.put_env(:salix_meet, :comma_test_session_status, :live)

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "already_active"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             case Store.get(meeting_id) do
               {:ok, %{"state" => state}, _} ->
                 not Map.has_key?(state, "pending_immediate_join")

               _ ->
                 false
             end
           end)

    assert length(RuntimeDriver.calls()) == initial_calls

    # Case B: session_status == :none -> re-dispatches RuntimeDriver.join exactly once.
    SystemsRuntime.put_env(:salix_meet, :comma_test_session_status, :none)

    assert {:ok, _doc, _etag} =
             Store.update_state_retrying(meeting_id, fn state ->
               state
               |> Map.put("status", "joining")
               |> Map.delete("joined_at")
               |> Map.put("join_dispatch", %{
                 "status" => "dispatched",
                 "attempt_count" => 1,
                 "completed_at" => stale_ms,
                 "claimed_at" => stale_ms
               })
             end)

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "already_active"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn ->
             length(RuntimeDriver.calls()) == initial_calls + 1 and
               case Store.get(meeting_id) do
                 {:ok, %{"state" => state}, _} ->
                   get_in(state, ["join_dispatch", "status"]) == "dispatched" and
                     not Map.has_key?(state, "pending_immediate_join")

                 _ ->
                   false
               end
           end)
  end

  test "returns reconciling instead of already_in_meeting or already_active when runtime_liveness is unavailable",
       %{source: source} do
    meet_url = "https://meet.google.com/rec-onci-lin"
    existing_id = "meet-reconciling-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _doc, _etag} =
             Store.create_once(existing_id,
               state: %{
                 "provider" => "comma",
                 "tenant_id" => source["tenant_id"],
                 "group_id" => source["group_id"],
                 "status" => "active",
                 "meet_url" => meet_url,
                 "runtime_liveness" => "unavailable",
                 "comma_ref" => %{
                   "conversation_id" => "conv-existing",
                   "router_agent_id" => source["agent_id"]
                 }
               }
             )

    other_conv_source =
      source
      |> Map.put("conversation_id", "conv-other")
      |> Map.put("message_id", "msg-other")
      |> Map.put("text", "join #{meet_url}")

    assert {:ok,
            %{
              "meeting_id" => ^existing_id,
              "status" => "reconciling",
              "runtime_liveness" => "unavailable",
              "provider" => "comma"
            }} = CommaProvider.join_from_router(other_conv_source, %{})
  end

  test "returns processing instead of already_in_meeting or already_active when meeting is processing or left",
       %{source: source} do
    meet_url = "https://meet.google.com/pro-cess-ing"
    source = Map.put(source, "text", "join #{meet_url}")

    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn -> length(RuntimeDriver.calls()) == 1 end)

    assert {:ok, _doc, _etag} =
             Store.update_state_retrying(meeting_id, fn state ->
               state
               |> Map.put("status", "processing")
               |> Map.put("left_at", 1_700_000_000)
             end)

    # Same-conversation reuse returns processing (not already_active).
    same_conv = Map.put(source, "message_id", "msg-same-processing")

    assert {:ok,
            %{
              "meeting_id" => ^meeting_id,
              "status" => "processing",
              "provider" => "comma"
            }} = CommaProvider.join_from_router(same_conv, %{})

    # Cross-conversation dedupe returns processing (not already_in_meeting).
    other_conv =
      source
      |> Map.put("conversation_id", SalixStore.Ids.new_conversation_id())
      |> Map.put("message_id", "msg-other-processing")

    assert {:ok,
            %{
              "meeting_id" => ^meeting_id,
              "status" => "processing",
              "existing_status" => "processing",
              "provider" => "comma"
            }} = CommaProvider.join_from_router(other_conv, %{})
  end

  test "rejoin propagates transient Store.get error instead of creating a duplicate meeting or overwriting index",
       %{source: source} do
    meet_url = "https://meet.google.com/rej-oine-err"
    source = Map.put(source, "text", "join #{meet_url}")

    assert {:ok, %{"meeting_id" => meeting_id, "status" => "joining"}} =
             CommaProvider.join_from_router(source, %{})

    assert settle_until(fn -> length(RuntimeDriver.calls()) == 1 end)

    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_status = SystemsRuntime.get_env(:salix_meet, :comma_test_session_status)
    SystemsRuntime.put_env(:salix_meet, :comma_test_session_status, :live)
    SecondReadFaultS3.arm(Keys.meet_state(meeting_id), prev_s3 || SalixStore.S3.Memory)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SecondReadFaultS3)

    on_exit(fn ->
      SecondReadFaultS3.disarm()

      if is_nil(prev_s3),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)

      if is_nil(prev_status),
        do: SystemsRuntime.delete_env(:salix_meet, :comma_test_session_status),
        else: SystemsRuntime.put_env(:salix_meet, :comma_test_session_status, prev_status)
    end)

    retry_source = Map.put(source, "message_id", "msg-rejoin-transient-err")
    assert {:error, :s3_read_timeout} = CommaProvider.join_from_router(retry_source, %{})

    # Must not have created a second meeting or overwritten the source index.
    assert length(RuntimeDriver.calls()) == 1

    if is_nil(prev_s3),
      do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
      else: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)

    SecondReadFaultS3.disarm()

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "already_active"}} =
             CommaProvider.join_from_router(retry_source, %{})
  end

  defp runtime_status(meeting_id, status, source_id) do
    event = %{
      "type" => "joiner_event",
      "meeting_id" => meeting_id,
      "joiner_event" => Map.merge(%{"type" => "status", "timestamp" => 1}, status)
    }

    assert {:ok, prepared} = RuntimeEvents.prepare(%{}, event)
    assert :ok = RuntimeEvents.apply(prepared, source_id)
  end
end
