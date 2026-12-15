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

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_scan_page = SystemsRuntime.get_env(:salix_im, :connect_scan_page_size)
    prev_lookup_page = SystemsRuntime.get_env(:salix_im, :active_connect_lookup_page_size)
    prev_tg_base = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
    prev_loop_mode = SystemsRuntime.get_env(:salix_im, :looping_list_s3_mode)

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
end
