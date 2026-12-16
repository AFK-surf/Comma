defmodule SalixIM.ProviderConnectScanPaginationTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{ProviderConnects, ProviderRuntime, WeChatConnects}
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Keys, S3}

  defmodule FakeTelegramAPI do
    use Elixir.Agent
    import Plug.Conn

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> [] end, name: __MODULE__)
    end

    def requests do
      Agent.get(__MODULE__, &Enum.reverse/1)
    end

    def reset do
      Agent.update(__MODULE__, fn _ -> [] end)
    end

    def init(opts), do: opts

    def call(conn, _opts) do
      if Process.whereis(__MODULE__) do
        Agent.update(__MODULE__, &[conn.request_path | &1])
      end

      body =
        cond do
          String.ends_with?(conn.request_path, "/getMe") ->
            %{
              "ok" => true,
              "result" => %{
                "id" => 900_001,
                "is_bot" => true,
                "first_name" => "Paginated Bot",
                "username" => "paginated_bot",
                "can_read_all_group_messages" => true
              }
            }

          String.ends_with?(conn.request_path, "/getUpdates") ->
            %{"ok" => true, "result" => []}

          true ->
            %{"ok" => true, "result" => true}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule LoopingListS3 do
    def list(_prefix, opts) do
      mode = SystemsRuntime.get_env(:salix_im, :looping_list_s3_mode, :repeating_token)

      case {mode, Keyword.get(opts, :continuation_token)} do
        {:repeating_token, nil} ->
          {:ok, %{objects: [%{key: "ctl/im_connects/g/a.json"}], next: "tok-1"}}

        {:repeating_token, "tok-1"} ->
          {:ok, %{objects: [%{key: "ctl/im_connects/g/b.json"}], next: "tok-1"}}

        {:non_advancing_key, nil} ->
          {:ok, %{objects: [%{key: "ctl/im_connects/g/b.json"}], next: "tok-2"}}

        {:non_advancing_key, "tok-2"} ->
          {:ok, %{objects: [%{key: "ctl/im_connects/g/a.json"}], next: nil}}
      end
    end
  end

  defmodule ScriptedS3 do
    def list(prefix, opts), do: SalixStore.S3.Fake.list(prefix, opts)
    def put(key, body, opts), do: SalixStore.S3.Fake.put(key, body, opts)

    def delete(key, opts) do
      case SystemsRuntime.get_env(:salix_im, :scripted_s3_delete_hook) do
        fun when is_function(fun, 1) -> fun.(key)
        _ -> :ok
      end

      SalixStore.S3.Fake.delete(key, opts)
    end

    def get(key, opts) do
      case SystemsRuntime.get_env(:salix_im, :scripted_s3_get_hook) do
        fun when is_function(fun, 1) -> fun.(key)
        _ -> :ok
      end

      SalixStore.S3.Fake.get(key, opts)
    end
  end

  defmodule TwoWayBarrier do
    use GenServer

    def start_link(keys), do: GenServer.start_link(__MODULE__, keys)

    def arrive(pid, key), do: GenServer.call(pid, {:arrive, key}, :infinity)

    @impl true
    def init(keys), do: {:ok, %{keys: MapSet.new(keys), waiting: [], released: false}}

    @impl true
    def handle_call({:arrive, key}, from, %{released: false} = state) do
      if MapSet.member?(state.keys, key) do
        waiting = [{key, from} | state.waiting]

        if length(waiting) == MapSet.size(state.keys) do
          Enum.each(waiting, fn {_k, waiter} -> GenServer.reply(waiter, :ok) end)
          {:noreply, %{state | waiting: [], released: true}}
        else
          {:noreply, %{state | waiting: waiting}}
        end
      else
        {:reply, :ok, state}
      end
    end

    def handle_call({:arrive, _key}, _from, state), do: {:reply, :ok, state}
  end

  defmodule BlockingGate do
    use GenServer

    def start_link({notify_pid, tag}), do: GenServer.start_link(__MODULE__, {notify_pid, tag})
    def start_link(notify_pid), do: start_link({notify_pid, :delete_started})

    def wait(pid), do: GenServer.call(pid, :wait, :infinity)

    @impl true
    def init({notify_pid, tag}), do: {:ok, %{notify_pid: notify_pid, tag: tag}}

    @impl true
    def handle_call(:wait, {caller_pid, _tag}, state) do
      send(state.notify_pid, {state.tag, caller_pid})
      {:noreply, state}
    end
  end

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_scan_page = SystemsRuntime.get_env(:salix_im, :connect_scan_page_size)
    prev_lookup_page = SystemsRuntime.get_env(:salix_im, :active_connect_lookup_page_size)
    prev_tg_base = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
    prev_loop_mode = SystemsRuntime.get_env(:salix_im, :looping_list_s3_mode)
    prev_get_hook = SystemsRuntime.get_env(:salix_im, :scripted_s3_get_hook)
    prev_delete_hook = SystemsRuntime.get_env(:salix_im, :scripted_s3_delete_hook)
    prev_delete_timeout = SystemsRuntime.get_env(:salix_im, :polled_index_delete_timeout_ms)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_im, :connect_scan_page_size, 2)
    SystemsRuntime.put_env(:salix_im, :active_connect_lookup_page_size, 2)
    start_supervised!(SalixStore.S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant)
    agent_id = SalixStore.Ids.new_agent_id(group_id)

    agent =
      SalixAgent.TestSupport.create_control_agent!(agent_id, %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _group} =
      CasRecord.update(Keys.ctl_group(group_id), fn rec ->
        Map.put(rec, "router_agent_id", agent["agent_id"])
      end)

    on_exit(fn ->
      restore_env(:salix_store, :s3_backend, prev_s3)
      restore_env(:salix_im, :connect_scan_page_size, prev_scan_page)
      restore_env(:salix_im, :active_connect_lookup_page_size, prev_lookup_page)
      restore_env(:salix_im, :telegram_api_base_url, prev_tg_base)
      restore_env(:salix_im, :looping_list_s3_mode, prev_loop_mode)
      restore_env(:salix_im, :scripted_s3_get_hook, prev_get_hook)
      restore_env(:salix_im, :scripted_s3_delete_hook, prev_delete_hook)
      restore_env(:salix_im, :polled_index_delete_timeout_ms, prev_delete_timeout)
    end)

    {:ok, tenant: tenant, group_id: group_id}
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  defp seed_connect!(tenant, group_id, connect_id, provider, extra) do
    now = SystemsClock.system_time(:second)

    rec =
      Map.merge(
        %{
          "connect_id" => connect_id,
          "tenant_id" => tenant,
          "group_id" => group_id,
          "provider" => provider,
          "status" => "connected",
          "created_at" => now,
          "updated_at" => now
        },
        extra
      )

    {:ok, saved} = CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), rec)
    saved
  end

  defp seed_multipage_corpus!(tenant, group_id) do
    %{
      slack_head:
        seed_connect!(tenant, group_id, "imc_01_slack", "slack", %{
          "app_id" => "A-HEAD",
          "oauth_state" => "oauth-state-head"
        }),
      feishu:
        seed_connect!(tenant, group_id, "imc_02_feishu", "feishu", %{
          "app_id" => "cli_feishu_02",
          "events" => "webhook"
        }),
      lark_socket:
        seed_connect!(tenant, group_id, "imc_03_lark_socket", "lark", %{
          "app_id" => "cli_lark_03",
          "app_secret" => "lark-secret-03",
          "events" => "socket"
        }),
      tg_webhook:
        seed_connect!(tenant, group_id, "imc_04_tg_webhook", "telegram", %{
          "bot_token" => "100:webhook",
          "bot_user_id" => "100",
          "managed_by" => "comma_product",
          "runtime_mode" => "webhook"
        }),
      tg_polled:
        seed_connect!(tenant, group_id, "imc_05_tg_polled", "telegram", %{
          "bot_token" => "200:polled",
          "bot_user_id" => "200"
        }),
      wechat_polled:
        seed_connect!(tenant, group_id, "imc_06_wechat_polled", "wechat", %{
          "managed_by" => "comma_product",
          "bot_user_id" => "wx-bot-06",
          "wechat_id" => "wx-user-06",
          "token" => "wx-tok-06",
          "base_url" => "https://ilinkai.weixin.qq.com"
        }),
      tg_polled_2:
        seed_connect!(tenant, group_id, "imc_07_tg_polled_2", "telegram", %{
          "bot_token" => "201:polled-2",
          "bot_user_id" => "201"
        }),
      wechat_pending:
        seed_connect!(tenant, group_id, "imc_08_wechat_pending", "wechat", %{
          "managed_by" => "comma_product",
          "status" => "pending",
          "disabled_at" => SystemsClock.system_time(:second)
        }),
      tg_deleted:
        seed_connect!(tenant, group_id, "imc_09_tg_deleted", "telegram", %{
          "bot_token" => "300:deleted",
          "bot_user_id" => "300",
          "deleted_at" => SystemsClock.system_time(:second)
        }),
      slack_tail:
        seed_connect!(tenant, group_id, "imc_10_slack_tail", "slack", %{
          "app_id" => "A-TAIL",
          "oauth_state" => "oauth-state-tail"
        })
    }
  end

  test "index_polled_connects/0 paginates across pages, excludes webhook/pending/deleted connects, and list_runtime_provider_connects/1 paginates its index with lazy cleanup",
       %{tenant: tenant, group_id: group_id} do
    corpus = seed_multipage_corpus!(tenant, group_id)

    assert :ok = ProviderConnects.index_polled_connects()

    # Only the 3 live polled connects are indexed (spanning 2 index pages at page_size=2).
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_polled["connect_id"]))
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_polled_2["connect_id"]))

    assert {:ok, _} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.wechat_polled["connect_id"]))

    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_webhook["connect_id"]))

    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.wechat_pending["connect_id"]))

    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_deleted["connect_id"]))

    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.slack_head["connect_id"]))

    # An unreadable object under ctl/im_connects/ does not break index-backed listing.
    corrupt_key = Keys.ctl_im_connect(group_id, "imc_00_corrupt")
    {:ok, _} = S3.put(corrupt_key, "not json")

    assert {:ok, listed} = ProviderConnects.list_runtime_provider_connects()

    assert Enum.map(listed, & &1["connect_id"]) == [
             corpus.tg_polled["connect_id"],
             corpus.tg_polled_2["connect_id"],
             corpus.wechat_polled["connect_id"]
           ]

    # Deleting a polled connect lazily removes its index entry on the next list.
    assert :ok =
             ProviderConnects.delete_im_connect(tenant, group_id, corpus.tg_polled["connect_id"])

    assert {:ok, listed_after_delete} = ProviderConnects.list_runtime_provider_connects()

    assert Enum.map(listed_after_delete, & &1["connect_id"]) == [
             corpus.tg_polled_2["connect_id"],
             corpus.wechat_polled["connect_id"]
           ]

    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_polled["connect_id"]))
  end

  test "corrupt leading record does not starve later healthy connects during backfill, reports non-ok telemetry, and retries only failed keys on subsequent passes",
       %{tenant: tenant, group_id: group_id} do
    start_supervised!(FakeTelegramAPI)
    base_url = BanditServer.serve_shared_plug!(FakeTelegramAPI)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, base_url)

    corrupt_key = Keys.ctl_im_connect(group_id, "imc_00_corrupt")
    {:ok, _} = S3.put(corrupt_key, "not json")
    corpus = seed_multipage_corpus!(tenant, group_id)

    # Backfill reports the error AND still indexes all subsequent healthy polled & Slack connects.
    assert {:error, {:connect_record_unavailable, ^corrupt_key, _reason}} =
             ProviderConnects.index_polled_connects()

    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_polled["connect_id"]))

    assert {:ok, _} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.wechat_polled["connect_id"]))

    assert {:ok, _} =
             CasRecord.get(Keys.ctl_im_slack_oauth_state(corpus.slack_tail["oauth_state"]))

    # ProviderRuntime keeps indexed?: false, records failed_index_keys, and emits a non-"ok" outcome while polling indexed bots.
    parent = SystemsRuntime.Proc.self()

    handler_id =
      "provider-runtime-backfill-telemetry-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:salix, :operation, :stop],
        fn _event, _measurements, meta, pid ->
          if meta[:operation] == "provider_poll" do
            send(pid, {:provider_poll_outcome, meta[:outcome]})
          end
        end,
        parent
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:noreply, state_after_first} =
             ProviderRuntime.handle_info(:poll, %{providers: ["telegram"], interval_ms: 60_000})

    assert state_after_first.indexed? == false
    assert state_after_first.failed_index_keys == [corrupt_key]
    assert_received {:provider_poll_outcome, outcome1}
    assert outcome1 != "ok"
    assert Enum.any?(FakeTelegramAPI.requests(), &String.ends_with?(&1, "/getUpdates"))

    # Pass 2 with the persistent corrupt record must NOT re-list ctl/im_connects/ and must NOT
    # re-read healthy non-polled connects — it retries only corrupt_key and still polls healthy bots.
    FakeTelegramAPI.reset()
    :ok = S3.Fake.reset_read_log()

    assert {:noreply, state_after_second} =
             ProviderRuntime.handle_info(:poll, state_after_first)

    assert state_after_second.indexed? == false
    assert state_after_second.failed_index_keys == [corrupt_key]
    assert_received {:provider_poll_outcome, outcome2}
    assert outcome2 != "ok"
    assert Enum.any?(FakeTelegramAPI.requests(), &String.ends_with?(&1, "/getUpdates"))

    reads = S3.Fake.read_log()

    refute Enum.any?(reads, fn
             {:list, prefix, _opts} -> prefix == Keys.ctl_im_connects_all_prefix()
             _ -> false
           end)

    refute Enum.member?(
             reads,
             {:get, Keys.ctl_im_connect(group_id, corpus.slack_head["connect_id"])}
           )

    assert Enum.member?(reads, {:get, corrupt_key})

    # Once the corrupt key is removed, the next retry clears failed_index_keys and marks indexed?: true.
    :ok = S3.delete(corrupt_key)

    assert {:noreply, state_after_fix} =
             ProviderRuntime.handle_info(:poll, state_after_second)

    assert state_after_fix.indexed? == true
    assert state_after_fix.failed_index_keys == nil
    assert_received {:provider_poll_outcome, "ok"}
  end

  test "malformed Telegram record missing group_id fails backfill without writing a broken index entry",
       %{tenant: tenant, group_id: group_id} do
    bad_key = Keys.ctl_im_connect(group_id, "imc_00_missing_group")

    {:ok, _} =
      CasRecord.create(bad_key, %{
        "connect_id" => "imc_00_missing_group",
        "provider" => "telegram",
        "status" => "connected",
        "bot_token" => "999:bad"
      })

    healthy =
      seed_connect!(tenant, group_id, "imc_01_healthy_tg", "telegram", %{
        "bot_token" => "101:healthy",
        "bot_user_id" => "101"
      })

    assert {:error, {:connect_record_unavailable, ^bad_key, :invalid_connect_record}} =
             ProviderConnects.index_polled_connects()

    # No broken index entry was written for the malformed record.
    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect("imc_00_missing_group"))

    # Direct index_polled_connect also rejects missing coordinates.
    assert {:error, :invalid_connect_record} =
             ProviderConnects.index_polled_connect(%{
               "provider" => "telegram",
               "group_id" => "",
               "connect_id" => "imc_empty"
             })

    # Healthy connects are listed cleanly without failing on a corrupt index entry.
    assert {:ok, listed} = ProviderConnects.list_runtime_provider_connects(["telegram"])
    assert Enum.map(listed, & &1["connect_id"]) == [healthy["connect_id"]]
  end

  test "non-string JSON fields in connect records are isolated to failed_index_keys without starving healthy connects or triggering global LIST on pass 2",
       %{tenant: tenant, group_id: group_id} do
    start_supervised!(FakeTelegramAPI)
    base_url = BanditServer.serve_shared_plug!(FakeTelegramAPI)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, base_url)

    bad_tg_key = Keys.ctl_im_connect(group_id, "imc_00_bad_group_type")

    {:ok, _} =
      CasRecord.create(bad_tg_key, %{
        "group_id" => %{},
        "connect_id" => "imc_00_bad_group_type",
        "provider" => "telegram",
        "status" => "connected",
        "bot_token" => "999:bad-type"
      })

    bad_slack_key = Keys.ctl_im_connect(group_id, "imc_00_bad_oauth_type")

    {:ok, _} =
      CasRecord.create(bad_slack_key, %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "connect_id" => "imc_00_bad_oauth_type",
        "provider" => "slack",
        "status" => "connected",
        "oauth_state" => %{}
      })

    corpus = seed_multipage_corpus!(tenant, group_id)

    parent = SystemsRuntime.Proc.self()

    handler_id =
      "provider-runtime-nonstring-fields-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:salix, :operation, :stop],
        fn _event, _measurements, meta, pid ->
          if meta[:operation] == "provider_poll" do
            send(pid, {:provider_poll_outcome, meta[:outcome]})
          end
        end,
        parent
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # Pass 1: cold start indexes all subsequent healthy Telegram, WeChat, and Slack connects,
    # isolates only the two bad keys into failed_index_keys, and emits non-"ok" telemetry.
    assert {:noreply, state_after_first} =
             ProviderRuntime.handle_info(:poll, %{providers: ["telegram"], interval_ms: 60_000})

    assert state_after_first.indexed? == false
    assert state_after_first.failed_index_keys == [bad_tg_key, bad_slack_key]
    assert_received {:provider_poll_outcome, outcome1}
    assert outcome1 != "ok"

    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_polled["connect_id"]))

    assert {:ok, _} =
             CasRecord.get(Keys.ctl_im_polled_connect(corpus.wechat_polled["connect_id"]))

    assert {:ok, _} =
             CasRecord.get(Keys.ctl_im_slack_oauth_state(corpus.slack_tail["oauth_state"]))

    # Pass 2: with global ctl/im_connects/ LIST faulted 503, retries only the two bad keys
    # (zero global LIST) and continues calling getUpdates for healthy connects.
    FakeTelegramAPI.reset()
    :ok = S3.Fake.set_fault({:fail, 503, :list, Keys.ctl_im_connects_all_prefix()})

    assert {:noreply, state_after_second} =
             ProviderRuntime.handle_info(:poll, state_after_first)

    assert state_after_second.indexed? == false
    assert state_after_second.failed_index_keys == [bad_tg_key, bad_slack_key]
    assert_received {:provider_poll_outcome, outcome2}
    assert outcome2 != "ok"

    get_updates = Enum.filter(FakeTelegramAPI.requests(), &String.ends_with?(&1, "/getUpdates"))
    assert length(get_updates) == 2
    assert {:error, _} = S3.list(Keys.ctl_im_connects_all_prefix())
  end

  test "list_runtime_provider_connects/1 fails closed on 503 or corrupt JSON without deleting index entries",
       %{tenant: tenant, group_id: group_id} do
    corpus = seed_multipage_corpus!(tenant, group_id)
    assert :ok = ProviderConnects.index_polled_connects()

    tg_id = corpus.tg_polled["connect_id"]
    tg_index_key = Keys.ctl_im_polled_connect(tg_id)
    tg_connect_key = Keys.ctl_im_connect(group_id, tg_id)

    # 503 reading the underlying connect record fails closed and preserves the index entry.
    :ok = S3.Fake.set_fault({:fail, 503, :get, tg_connect_key})

    assert {:error, {:connect_record_unavailable, ^tg_connect_key, _reason}} =
             ProviderConnects.list_runtime_provider_connects(["telegram"])

    assert {:ok, _} = CasRecord.get(tg_index_key)

    # Corrupt JSON in the index entry itself fails closed and preserves the index entry.
    {:ok, _} = S3.put(tg_index_key, "not json")

    assert {:error, {:connect_record_unavailable, ^tg_index_key, _reason}} =
             ProviderConnects.list_runtime_provider_connects(["telegram"])

    assert {:ok, %{body: "not json"}} = S3.get(tg_index_key)
  end

  test "new Telegram connects and activated WeChat connects are indexed without backfill while pending WeChat connects are excluded",
       %{tenant: tenant, group_id: group_id} do
    start_supervised!(FakeTelegramAPI)
    base_url = BanditServer.serve_shared_plug!(FakeTelegramAPI)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, base_url)

    assert {:ok, tg_connect} =
             ProviderConnects.create_telegram_im_connect(tenant, group_id, %{
               "bot_token" => "900001:secret-token"
             })

    assert {:ok, pending_wx} =
             WeChatConnects.create(tenant, group_id, "usr_owner", %{
               "qrcode" => "qr-code-1",
               "qrcode_img_content" => "https://example.com/qr.png"
             })

    # Pending WeChat connect is not indexed yet; newly created Telegram connect already is.
    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(pending_wx["connect_id"]))

    assert {:ok, before_activate} = ProviderConnects.list_runtime_provider_connects()
    assert Enum.map(before_activate, & &1["connect_id"]) == [tg_connect["connect_id"]]

    # Prepare and activate the WeChat connect.
    {:ok, _prepared} =
      CasRecord.update(
        Keys.ctl_im_connect(group_id, pending_wx["connect_id"]),
        fn rec ->
          Map.merge(rec, %{
            "status" => "prepared",
            "bot_user_id" => "wx-bot-activated",
            "wechat_id" => "wx-user-activated",
            "token" => "wx-secret-token",
            "base_url" => "https://ilinkai.weixin.qq.com"
          })
        end,
        create: false
      )

    assert {:ok, active_wx} =
             WeChatConnects.activate(tenant, group_id, pending_wx["connect_id"])

    assert {:ok, after_activate} = ProviderConnects.list_runtime_provider_connects()

    assert MapSet.new(Enum.map(after_activate, & &1["connect_id"])) ==
             MapSet.new([tg_connect["connect_id"], active_wx["connect_id"]])
  end

  test "index_socket_connects/0 and global lookup helpers paginate across multiple pages",
       %{tenant: tenant, group_id: group_id} do
    corpus = seed_multipage_corpus!(tenant, group_id)

    assert :ok = ProviderConnects.index_socket_connects()
    assert {:ok, socket_connects} = ProviderConnects.list_socket_connects()
    assert Enum.map(socket_connects, & &1["connect_id"]) == [corpus.lark_socket["connect_id"]]

    # Legacy unindexed Slack connect on last page is indexed by startup backfill, then resolves O(1).
    assert :ok = ProviderConnects.index_slack_oauth_states()

    assert {:ok, found_oauth} =
             ProviderConnects.find_slack_im_connect_by_oauth_state("oauth-state-tail")

    assert found_oauth["connect_id"] == corpus.slack_tail["connect_id"]

    # Single-id and batch active lookups find connects on later pages.
    assert {:ok, found_single} =
             ProviderConnects.find_active_im_connect_by_id(corpus.slack_tail["connect_id"])

    assert found_single["connect_id"] == corpus.slack_tail["connect_id"]

    assert {:ok, found_batch} =
             ProviderConnects.find_active_im_connects_by_ids([
               corpus.slack_head["connect_id"],
               corpus.slack_tail["connect_id"],
               corpus.tg_deleted["connect_id"]
             ])

    assert Map.keys(found_batch) |> Enum.sort() == [
             corpus.slack_head["connect_id"],
             corpus.slack_tail["connect_id"]
           ]

    # Duplicate connect_id across pages still fails closed.
    other_group_id = SalixStore.Ids.new_group_id(tenant)

    seed_connect!(tenant, other_group_id, corpus.slack_tail["connect_id"], "slack", %{
      "app_id" => "A-DUP-TAIL"
    })

    assert {:error, :duplicate_connect_id} =
             ProviderConnects.find_active_im_connects_by_ids([corpus.slack_tail["connect_id"]])
  end

  test "Slack oauth_state index covers create, reset_oauth, complete, and delete lifecycle",
       %{tenant: tenant, group_id: group_id} do
    {:ok, created} =
      ProviderConnects.create_slack_im_connect(tenant, group_id, %{
        "app_id" => "A-OAUTH-LIFE",
        "client_id" => "client-1",
        "client_secret" => "secret-1",
        "signing_secret" => "sign-1"
      })

    connect_id = created["connect_id"]
    {:ok, raw} = CasRecord.get(Keys.ctl_im_connect(group_id, connect_id))
    state1 = raw["oauth_state"]

    # O(1) lookup succeeds even when ctl/im_connects/ LIST fails (fault remains unconsumed).
    :ok = S3.Fake.set_fault({:fail, 503, :list, Keys.ctl_im_connects_all_prefix()})
    assert {:ok, found1} = ProviderConnects.find_slack_im_connect_by_oauth_state(state1)
    assert found1["connect_id"] == connect_id
    assert {:error, _} = S3.list(Keys.ctl_im_connects_all_prefix())

    # reset_oauth rotates the index to the new state and removes the old state index.
    {:ok, _updated} =
      ProviderConnects.update_slack_im_connect(tenant, group_id, connect_id, %{
        "reset_oauth" => true
      })

    {:ok, raw2} = CasRecord.get(Keys.ctl_im_connect(group_id, connect_id))
    state2 = raw2["oauth_state"]
    assert state2 != state1
    assert {:error, :not_found} = CasRecord.get(Keys.ctl_im_slack_oauth_state(state1))
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_slack_oauth_state(state2))

    :ok = S3.Fake.set_fault({:fail, 503, :list, Keys.ctl_im_connects_all_prefix()})
    assert {:ok, found2} = ProviderConnects.find_slack_im_connect_by_oauth_state(state2)
    assert found2["connect_id"] == connect_id
    assert {:error, _} = S3.list(Keys.ctl_im_connects_all_prefix())

    # Completing OAuth keeps the oauth_state index for valid re-authorization (zero S3.list).
    assert {:ok, _completed} =
             ProviderConnects.complete_slack_im_connect_oauth(raw2, %{
               "bot_token" => "xoxb-1",
               "bot_id" => "B1",
               "bot_user_id" => "U1",
               "bot_username" => "bot1",
               "workspace_id" => "T1",
               "workspace_name" => "Workspace",
               "owner_user_id" => "U-OWNER"
             })

    :ok = S3.Fake.set_fault({:fail, 503, :list, Keys.ctl_im_connects_all_prefix()})
    assert {:ok, found_reauth} = ProviderConnects.find_slack_im_connect_by_oauth_state(state2)
    assert found_reauth["connect_id"] == connect_id
    assert {:error, _} = S3.list(Keys.ctl_im_connects_all_prefix())

    # Concurrent reset_oauth invalidates stale completion attempts while keeping the new state valid.
    {:ok, _reset_again} =
      ProviderConnects.update_slack_im_connect(tenant, group_id, connect_id, %{
        "reset_oauth" => true
      })

    {:ok, raw3} = CasRecord.get(Keys.ctl_im_connect(group_id, connect_id))
    state3 = raw3["oauth_state"]
    assert state3 != state2
    assert {:error, :not_found} = CasRecord.get(Keys.ctl_im_slack_oauth_state(state2))

    assert {:error, :stale_oauth_state} =
             ProviderConnects.complete_slack_im_connect_oauth(raw2, %{
               "bot_token" => "xoxb-stale",
               "bot_id" => "B-STALE",
               "bot_user_id" => "U-STALE",
               "bot_username" => "bot_stale",
               "workspace_id" => "T-STALE",
               "workspace_name" => "Stale Workspace",
               "owner_user_id" => "U-OWNER"
             })

    :ok = S3.Fake.set_fault({:fail, 503, :list, Keys.ctl_im_connects_all_prefix()})
    assert {:ok, found3} = ProviderConnects.find_slack_im_connect_by_oauth_state(state3)
    assert found3["connect_id"] == connect_id
    assert {:error, _} = S3.list(Keys.ctl_im_connects_all_prefix())

    # Deleting a Slack connect also removes any remaining oauth_state index entry.
    assert :ok = ProviderConnects.delete_im_connect(tenant, group_id, connect_id)
    assert {:error, :not_found} = CasRecord.get(Keys.ctl_im_slack_oauth_state(state3))

    # A Slack connect with a malformed non-string oauth_state can still be deleted and retried cleanly.
    bad_slack_id = "imc_bad_oauth_delete"
    bad_slack_key = Keys.ctl_im_connect(group_id, bad_slack_id)

    {:ok, _} =
      CasRecord.create(bad_slack_key, %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "connect_id" => bad_slack_id,
        "provider" => "slack",
        "status" => "connected",
        "oauth_state" => %{}
      })

    assert {:error, :not_found} = ProviderConnects.find_slack_im_connect_by_oauth_state(%{})
    assert :ok = ProviderConnects.delete_im_connect(tenant, group_id, bad_slack_id)
    assert :ok = ProviderConnects.delete_im_connect(tenant, group_id, bad_slack_id)
  end

  test "ProviderRuntime backfills on the first poll pass and polls via index without listing ctl/im_connects/ on subsequent passes",
       %{tenant: tenant, group_id: group_id} do
    start_supervised!(FakeTelegramAPI)
    base_url = BanditServer.serve_shared_plug!(FakeTelegramAPI)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, base_url)

    corpus = seed_multipage_corpus!(tenant, group_id)

    # First pass backfills across pages and marks state.indexed? = true.
    assert {:noreply, state_after_first} =
             ProviderRuntime.handle_info(:poll, %{providers: ["telegram"], interval_ms: 60_000})

    assert state_after_first.indexed? == true
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(corpus.tg_polled["connect_id"]))

    # Clear recorded requests and fault LIST on ctl/im_connects/: second pass must still call getUpdates
    # and must not consume the global LIST fault.
    FakeTelegramAPI.reset()
    :ok = S3.Fake.set_fault({:fail, 503, :list, Keys.ctl_im_connects_all_prefix()})

    assert {:noreply, state_after_second} =
             ProviderRuntime.handle_info(:poll, state_after_first)

    assert state_after_second.indexed? == true
    get_updates = Enum.filter(FakeTelegramAPI.requests(), &String.ends_with?(&1, "/getUpdates"))
    assert length(get_updates) == 2
    assert {:error, _} = S3.list(Keys.ctl_im_connects_all_prefix())
  end

  test "paginated S3 scan fails closed on repeating continuation token or non-advancing keys" do
    SystemsRuntime.put_env(:salix_store, :s3_backend, LoopingListS3)

    SystemsRuntime.put_env(:salix_im, :looping_list_s3_mode, :repeating_token)

    assert {:error, {:connect_scan_failed, :invalid_continuation_page}} =
             ProviderConnects.list_runtime_provider_connects(["telegram"])

    SystemsRuntime.put_env(:salix_im, :looping_list_s3_mode, :non_advancing_key)

    assert {:error, {:connect_scan_failed, :invalid_continuation_page}} =
             ProviderConnects.find_active_im_connects_by_ids(["a"])
  end

  test "wechat error connects are excluded/cleaned from polled index while prepared wechat and error telegram connects stay indexed",
       %{tenant: tenant, group_id: group_id} do
    wx_error =
      seed_connect!(tenant, group_id, "imc_err_wx", "wechat", %{
        "status" => "error",
        "wechat_id" => "wx-err-user",
        "token" => "wx-err-tok",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    tg_error =
      seed_connect!(tenant, group_id, "imc_err_tg", "telegram", %{
        "status" => "error",
        "bot_token" => "400:err",
        "bot_user_id" => "400"
      })

    tg_active =
      seed_connect!(tenant, group_id, "imc_active_tg", "telegram", %{
        "status" => "connected",
        "bot_token" => "401:ok",
        "bot_user_id" => "401"
      })

    wx_active =
      seed_connect!(tenant, group_id, "imc_active_wx", "wechat", %{
        "status" => "connected",
        "wechat_id" => "wx-ok-user",
        "token" => "wx-ok-tok",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    wx_prepared =
      seed_connect!(tenant, group_id, "imc_prepared_wx", "wechat", %{
        "status" => "prepared",
        "wechat_id" => "wx-prep-user",
        "token" => "wx-prep-tok",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    # 1. index_polled_connects/0 excludes WeChat status="error" but keeps Telegram status="error",
    #    WeChat "connected", and WeChat "prepared" indexed.
    assert :ok = ProviderConnects.index_polled_connects()

    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(wx_error["connect_id"]))

    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(tg_error["connect_id"]))
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(tg_active["connect_id"]))
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(wx_active["connect_id"]))
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(wx_prepared["connect_id"]))

    # 2. mark_im_connect_error/3 eagerly deletes WeChat polled index, but preserves Telegram polled index.
    assert :ok =
             ProviderConnects.mark_im_connect_error(
               group_id,
               wx_active["connect_id"],
               "session expired"
             )

    assert {:error, :not_found} =
             CasRecord.get(Keys.ctl_im_polled_connect(wx_active["connect_id"]))

    assert :ok =
             ProviderConnects.mark_im_connect_error(
               group_id,
               tg_active["connect_id"],
               "bot token revoked"
             )

    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(tg_active["connect_id"]))

    # 3. Stale index entry pointing to WeChat status="error" is lazily deleted and excluded,
    #    while WeChat status="prepared" stays indexed and is excluded from active runtime listing.
    stale_index_key = Keys.ctl_im_polled_connect(wx_error["connect_id"])

    {:ok, _} =
      CasRecord.create(stale_index_key, %{
        "group_id" => group_id,
        "connect_id" => wx_error["connect_id"],
        "created_at" => SystemsClock.system_time(:second)
      })

    assert {:ok, wx_listed} = ProviderConnects.list_runtime_provider_connects(["wechat"])
    assert wx_listed == []
    assert {:error, :not_found} = CasRecord.get(stale_index_key)
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(wx_prepared["connect_id"]))

    # 4. Telegram status="error" is not deleted on runtime list and resumes immediately once restored to "connected".
    assert {:ok, []} = ProviderConnects.list_runtime_provider_connects(["telegram"])
    assert {:ok, _} = CasRecord.get(Keys.ctl_im_polled_connect(tg_error["connect_id"]))

    {:ok, _} =
      CasRecord.update(Keys.ctl_im_connect(group_id, tg_error["connect_id"]), fn rec ->
        Map.put(rec, "status", "connected")
      end)

    assert {:ok, [resumed_tg]} = ProviderConnects.list_runtime_provider_connects(["telegram"])
    assert resumed_tg["connect_id"] == tg_error["connect_id"]
  end

  test "concurrent polled index reads fail closed on corrupt index or unreadable connect record",
       %{tenant: tenant, group_id: group_id} do
    wx_ok =
      seed_connect!(tenant, group_id, "imc_conc_ok", "wechat", %{
        "status" => "connected",
        "wechat_id" => "wx-conc-ok",
        "token" => "wx-conc-ok",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    assert :ok = ProviderConnects.index_polled_connect(wx_ok)

    # Healthy listing returns wx_ok before any fault is injected.
    assert {:ok, [listed_ok]} = ProviderConnects.list_runtime_provider_connects(["wechat"])
    assert listed_ok["connect_id"] == wx_ok["connect_id"]

    # Corrupt index entry fails closed.
    bad_index_key = Keys.ctl_im_polled_connect("imc_conc_bad_index")
    {:ok, _} = S3.put(bad_index_key, "not json")

    assert {:error, {:connect_record_unavailable, ^bad_index_key, _reason}} =
             ProviderConnects.list_runtime_provider_connects(["wechat"])

    :ok = S3.delete(bad_index_key)

    # Corrupt connect record referenced by a valid index entry fails closed.
    bad_connect_id = "imc_conc_bad_connect"
    bad_connect_key = Keys.ctl_im_connect(group_id, bad_connect_id)
    {:ok, _} = S3.put(bad_connect_key, "not json")

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_polled_connect(bad_connect_id), %{
        "group_id" => group_id,
        "connect_id" => bad_connect_id,
        "created_at" => SystemsClock.system_time(:second)
      })

    assert {:error, {:connect_record_unavailable, ^bad_connect_key, _reason}} =
             ProviderConnects.list_runtime_provider_connects(["wechat"])
  end

  test "polled index reads overlap concurrently and preserve deterministic order",
       %{tenant: tenant, group_id: group_id} do
    wx_a =
      seed_connect!(tenant, group_id, "imc_bar_a", "wechat", %{
        "status" => "connected",
        "wechat_id" => "wx-bar-a",
        "token" => "wx-tok-a",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    wx_b =
      seed_connect!(tenant, group_id, "imc_bar_b", "wechat", %{
        "status" => "connected",
        "wechat_id" => "wx-bar-b",
        "token" => "wx-tok-b",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    assert :ok = ProviderConnects.index_polled_connect(wx_a)
    assert :ok = ProviderConnects.index_polled_connect(wx_b)

    key_a = Keys.ctl_im_polled_connect(wx_a["connect_id"])
    key_b = Keys.ctl_im_polled_connect(wx_b["connect_id"])
    barrier = start_supervised!({TwoWayBarrier, [key_a, key_b]})

    SystemsRuntime.put_env(:salix_store, :s3_backend, ScriptedS3)
    SystemsRuntime.put_env(:salix_im, :scripted_s3_get_hook, &TwoWayBarrier.arrive(barrier, &1))

    assert {:ok, listed} = ProviderConnects.list_runtime_provider_connects(["wechat"])
    assert Enum.map(listed, & &1["connect_id"]) == [wx_a["connect_id"], wx_b["connect_id"]]
  end

  test "slow stale-index delete times out independently without blocking healthy connects",
       %{tenant: tenant, group_id: group_id} do
    wx_healthy =
      seed_connect!(tenant, group_id, "imc_slow_del_ok", "wechat", %{
        "status" => "connected",
        "wechat_id" => "wx-slow-del-ok",
        "token" => "wx-tok-ok",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    wx_stale =
      seed_connect!(tenant, group_id, "imc_slow_del_err", "wechat", %{
        "status" => "error",
        "wechat_id" => "wx-slow-del-err",
        "token" => "wx-tok-err",
        "base_url" => "https://ilinkai.weixin.qq.com"
      })

    assert :ok = ProviderConnects.index_polled_connect(wx_healthy)

    stale_key = Keys.ctl_im_polled_connect(wx_stale["connect_id"])

    {:ok, _} =
      CasRecord.create(stale_key, %{
        "group_id" => group_id,
        "connect_id" => wx_stale["connect_id"],
        "created_at" => SystemsClock.system_time(:second)
      })

    gate = start_supervised!({BlockingGate, SystemsRuntime.Proc.self()})

    SystemsRuntime.put_env(:salix_store, :s3_backend, ScriptedS3)
    SystemsRuntime.put_env(:salix_im, :polled_index_delete_timeout_ms, 50)

    SystemsRuntime.put_env(:salix_im, :scripted_s3_delete_hook, fn
      ^stale_key -> BlockingGate.wait(gate)
      _other -> :ok
    end)

    assert {:ok, [listed]} = ProviderConnects.list_runtime_provider_connects(["wechat"])
    assert listed["connect_id"] == wx_healthy["connect_id"]

    assert_received {:delete_started, task_pid}
    refute Process.alive?(task_pid)

    # mark_im_connect_error/3 also bounds slow S3.delete and returns :ok.
    healthy_index_key = Keys.ctl_im_polled_connect(wx_healthy["connect_id"])

    SystemsRuntime.put_env(:salix_im, :scripted_s3_delete_hook, fn
      ^healthy_index_key -> BlockingGate.wait(gate)
      _other -> :ok
    end)

    assert :ok =
             ProviderConnects.mark_im_connect_error(
               group_id,
               wx_healthy["connect_id"],
               "session expired"
             )

    assert_received {:delete_started, mark_del_pid}
    refute Process.alive?(mark_del_pid)
  end

  test "stale polled index cleanup caps deletions to a single concurrency wave per pass",
       %{tenant: tenant, group_id: group_id} do
    stale_keys =
      for i <- 1..20 do
        connect_id = "imc_cap_err_#{String.pad_leading(Integer.to_string(i), 2, "0")}"

        _ =
          seed_connect!(tenant, group_id, connect_id, "wechat", %{
            "status" => "error",
            "wechat_id" => "wx-cap-#{i}",
            "token" => "wx-cap-tok-#{i}",
            "base_url" => "https://ilinkai.weixin.qq.com"
          })

        stale_key = Keys.ctl_im_polled_connect(connect_id)

        {:ok, _} =
          CasRecord.create(stale_key, %{
            "group_id" => group_id,
            "connect_id" => connect_id,
            "created_at" => SystemsClock.system_time(:second)
          })

        stale_key
      end

    assert {:ok, []} = ProviderConnects.list_runtime_provider_connects(["wechat"])

    remaining =
      Enum.count(stale_keys, fn key ->
        match?({:ok, _}, CasRecord.get(key))
      end)

    assert remaining == 4
  end

  test "killing the poll_once caller cancels in-flight leased poll tasks before issuing HTTP requests",
       %{tenant: tenant, group_id: group_id} do
    start_supervised!(FakeTelegramAPI)
    base_url = BanditServer.serve_shared_plug!(FakeTelegramAPI)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, base_url)
    FakeTelegramAPI.reset()

    tg =
      seed_connect!(tenant, group_id, "imc_cancel_leased_tg", "telegram", %{
        "bot_token" => "501:cancel",
        "bot_user_id" => "501"
      })

    assert :ok = ProviderConnects.index_polled_connect(tg)

    gate = start_supervised!({BlockingGate, {SystemsRuntime.Proc.self(), :poll_worker_blocked}})
    reads = start_supervised!({Elixir.Agent, fn -> 0 end})
    connect_key = Keys.ctl_im_connect(group_id, tg["connect_id"])

    SystemsRuntime.put_env(:salix_store, :s3_backend, ScriptedS3)

    SystemsRuntime.put_env(:salix_im, :scripted_s3_get_hook, fn
      ^connect_key ->
        count = Elixir.Agent.get_and_update(reads, fn n -> {n + 1, n + 1} end)
        if count == 2, do: BlockingGate.wait(gate)
        :ok

      _other ->
        :ok
    end)

    caller = spawn(fn -> ProviderRuntime.poll_once(["telegram"]) end)

    worker_pid = receive do: ({:poll_worker_blocked, pid} -> pid)
    assert {:ok, _} = S3.get(Keys.ctl_im_telegram_poll_lease(tg["connect_id"]))

    worker_ref = Process.monitor(worker_pid)
    Process.exit(caller, :kill)

    receive do: ({:DOWN, ^worker_ref, :process, ^worker_pid, _reason} -> :ok)
    refute Process.alive?(worker_pid)
    assert FakeTelegramAPI.requests() == []
  end

  test "ProviderRuntime GenServer survives linked child exits during both index read and poll_connect and recovers on the next pass",
       %{tenant: tenant, group_id: group_id} do
    start_supervised!(FakeTelegramAPI)
    base_url = BanditServer.serve_shared_plug!(FakeTelegramAPI)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, base_url)

    tg =
      seed_connect!(tenant, group_id, "imc_crash_iso_tg", "telegram", %{
        "bot_token" => "500:iso",
        "bot_user_id" => "500"
      })

    assert :ok = ProviderConnects.index_polled_connect(tg)

    parent = SystemsRuntime.Proc.self()

    handler_id =
      "provider-runtime-crash-isolation-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:salix, :operation, :stop],
        fn _event, _measurements, meta, pid ->
          if meta[:operation] == "provider_poll" do
            send(pid, {:provider_poll_outcome, meta[:outcome]})
          end
        end,
        parent
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    pid =
      start_supervised!(
        {ProviderRuntime,
         name: __MODULE__.CrashIsoRuntime,
         providers: ["telegram"],
         interval_ms: 60_000,
         indexed?: true}
      )

    index_key = Keys.ctl_im_polled_connect(tg["connect_id"])
    connect_key = Keys.ctl_im_connect(group_id, tg["connect_id"])

    SystemsRuntime.put_env(:salix_store, :s3_backend, ScriptedS3)

    # Phase 1: linked child exits abnormally during polled index read.
    SystemsRuntime.put_env(:salix_im, :scripted_s3_get_hook, fn
      ^index_key ->
        ref = make_ref()
        spawn_link(fn -> exit(:injected_linked_child_crash) end)
        receive do: (^ref -> :ok)

      _other ->
        :ok
    end)

    send(pid, :poll)
    _ = :sys.get_state(pid, :infinity)

    assert Process.alive?(pid)
    assert Process.whereis(__MODULE__.CrashIsoRuntime) == pid
    assert_received {:provider_poll_outcome, outcome1}
    assert outcome1 != "ok"

    # Recovery after index-read fault clears.
    SystemsRuntime.delete_env(:salix_im, :scripted_s3_get_hook)
    FakeTelegramAPI.reset()

    send(pid, :poll)
    _ = :sys.get_state(pid, :infinity)

    assert Process.alive?(pid)
    assert Process.whereis(__MODULE__.CrashIsoRuntime) == pid
    assert_received {:provider_poll_outcome, "ok"}
    assert Enum.any?(FakeTelegramAPI.requests(), &String.ends_with?(&1, "/getUpdates"))

    # Phase 2: index read succeeds, then linked child exits abnormally during poll_connect
    # (2nd GET of connect_key happens inside with_poll_lease -> get_active_connect_by_id).
    reads = start_supervised!({Elixir.Agent, fn -> 0 end})
    FakeTelegramAPI.reset()

    SystemsRuntime.put_env(:salix_im, :scripted_s3_get_hook, fn
      ^connect_key ->
        count = Elixir.Agent.get_and_update(reads, fn n -> {n + 1, n + 1} end)

        if count == 2 do
          send(parent, :poll_connect_fault_injected)
          ref = make_ref()
          spawn_link(fn -> exit(:injected_poll_linked_child_crash) end)
          receive do: (^ref -> :ok)
        end

        :ok

      _other ->
        :ok
    end)

    send(pid, :poll)
    _ = :sys.get_state(pid, :infinity)

    assert Process.alive?(pid)
    assert Process.whereis(__MODULE__.CrashIsoRuntime) == pid
    assert_received :poll_connect_fault_injected
    assert_received {:provider_poll_outcome, "ok"}
    refute Enum.any?(FakeTelegramAPI.requests(), &String.ends_with?(&1, "/getUpdates"))

    # Recovery after poll_connect fault clears (clear the un-released lease left by the killed task).
    SystemsRuntime.delete_env(:salix_im, :scripted_s3_get_hook)
    _ = S3.delete(Keys.ctl_im_telegram_poll_lease(tg["connect_id"]))
    FakeTelegramAPI.reset()

    send(pid, :poll)
    _ = :sys.get_state(pid, :infinity)

    assert Process.alive?(pid)
    assert Process.whereis(__MODULE__.CrashIsoRuntime) == pid
    assert_received {:provider_poll_outcome, "ok"}
    assert Enum.any?(FakeTelegramAPI.requests(), &String.ends_with?(&1, "/getUpdates"))
  end
end
