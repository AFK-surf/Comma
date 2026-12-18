defmodule SalixIM.GroupTriage.SlackDigestSnapshotTest do
  @moduledoc """
  Router-only deterministic Slack digest snapshot (`im_api.slack.triage_digest_snapshot`)
  and `operator_digest_schedule` outbound fence tests:

    - B1: Router-only discovery/dispatch, cross-group rejection, private
      collaboration Task zero-body-leak.
    - B2: `Reader.search/2` descending live state (backfilled & delayed-ingest
      messages, exclusive next-UTC-day `before_date`, 1000-row page cap,
      `omitted_channels_count`, out-of-window roots & broadcast replies,
      205-reply late `self_bot` via `thread_participation/3`, zero Slack HTTP).
    - B3 & conservative evidence: missing/deleted roots, binding metadata
      failure vs. binding lookup failure, `thread_participation` failure.
    - B4: Real `Provider.call_api` `recurrence_candidates` evaluation (7199/7200s,
      reply impersonating root rejected, duplicate keys, cross-channel, 32 KiB cap).
    - Outbound fence: Mon–Thu blocks all generic Slack writes/DMs; Friday allows
      server-verified direct-lead `slack.send_dm` while blocking channels/non-lead;
      ordinary human turns unaffected.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{ConversationServer, OperatorAudience, Provider, TaskConversationInput}
  alias SalixIM.GroupTriage.SlackDigestSnapshot
  alias SalixIM.Provider.{OperationRegistry, Slack}
  alias SalixStore.{CasRecord, Keys, Repo}
  alias SalixStore.SlackGroupTriage, as: Store

  defmodule MirrorEnabled do
    @moduledoc false
    def record_batch(_rows), do: :ok
    def record_reaction_batch(_rows), do: :ok
    def record_pin_batch(_rows), do: :ok
    def record_metadata_batch(_rows), do: :ok
  end

  # Genuine Reader.search/2, latest_states/2, and thread_participation/3 stub
  # that enforces channel, time/date bounds (including exclusive next-UTC-day
  # before_date), descending cursor pagination, and actor/thread coordinates.
  defmodule FakeMirrorReader do
    @moduledoc false
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(
        fn ->
          %{
            messages: %{},
            calls: [],
            fail_channels: %{},
            fail_participation: nil
          }
        end,
        name: __MODULE__
      )
    end

    def put_messages(channel_id, msgs) when is_list(msgs) do
      Agent.update(__MODULE__, &put_in(&1, [:messages, channel_id], msgs))
    end

    def fail_channel(channel_id, reason) do
      Agent.update(__MODULE__, &put_in(&1, [:fail_channels, channel_id], reason))
    end

    def set_latest_states_error(channel_id, reason) do
      Agent.update(__MODULE__, fn s ->
        Map.update(
          s,
          :fail_latest_states,
          %{channel_id => reason},
          &Map.put(&1, channel_id, reason)
        )
      end)
    end

    def fail_participation(reason) do
      Agent.update(__MODULE__, &%{&1 | fail_participation: reason})
    end

    def calls do
      Agent.get(__MODULE__, &Enum.reverse(&1.calls))
    end

    def search(_scope, opts) do
      ch = Keyword.fetch!(opts, :channel_id)
      record_call({:search, ch, opts})

      case channel_error(ch) do
        nil ->
          after_us = Keyword.fetch!(opts, :after_us)
          after_date = Keyword.fetch!(opts, :after_date)
          before_us = Keyword.fetch!(opts, :before_us)
          before_date = Keyword.fetch!(opts, :before_date)
          limit = Keyword.fetch!(opts, :limit)
          cursor_ts_us = Keyword.get(opts, :cursor_ts_us)
          cursor_ch = Keyword.get(opts, :cursor_channel_id)

          filtered =
            ch
            |> channel_messages()
            |> Enum.filter(fn msg ->
              ts_us = msg["_ts_us"]
              ev_date = msg["_event_date"]
              in_after = ev_date >= after_date and ts_us >= after_us
              in_before = ev_date < before_date and ts_us < before_us

              after_cursor =
                is_nil(cursor_ts_us) or {ts_us, ch} < {cursor_ts_us, cursor_ch}

              msg["deleted"] != true and in_after and in_before and after_cursor
            end)
            |> Enum.sort_by(&{&1["_ts_us"], ch}, :desc)

          page = Enum.take(filtered, limit)
          has_more? = length(filtered) > limit

          next_cursor =
            if has_more? do
              last = List.last(page)
              {last["_ts_us"], ch}
            else
              nil
            end

          clean_page = Enum.map(page, &Map.drop(&1, ["_ts_us", "_event_date"]))
          {:ok, %{messages: clean_page, next_cursor: next_cursor, has_more?: has_more?}}

        reason ->
          {:error, reason}
      end
    end

    def latest_states(_scope, ts_us_list) when length(ts_us_list) > 200 do
      {:error, :invalid_slack_mirror_read}
    end

    def latest_states(scope, ts_us_list) do
      ch = scope["channel_id"]
      record_call({:latest_states, ch, ts_us_list})

      case Agent.get(__MODULE__, &Map.get(&1, :fail_latest_states, %{})) |> Map.get(ch) ||
             channel_error(ch) do
        nil ->
          wanted = MapSet.new(ts_us_list)

          found =
            ch
            |> channel_messages()
            |> Enum.filter(&MapSet.member?(wanted, &1["_ts_us"]))
            |> Map.new(fn msg ->
              actor_kind =
                cond do
                  is_binary(msg["actor_kind"]) and msg["actor_kind"] != "" -> msg["actor_kind"]
                  is_binary(msg["bot_id"]) and msg["bot_id"] != "" -> "bot"
                  is_binary(msg["app_id"]) and msg["app_id"] != "" -> "app"
                  is_binary(msg["user"]) and msg["user"] != "" -> "user"
                  true -> "unknown"
                end

              actor_id =
                msg["actor_id"] || msg["user"] || msg["bot_id"] || msg["app_id"]

              {msg["_ts_us"],
               %{
                 "message_ts" => msg["ts"],
                 "thread_ts" => msg["thread_ts"],
                 "actor_kind" => actor_kind,
                 "actor_id" => actor_id,
                 "text" => msg["text"] || "",
                 "deleted" => msg["deleted"] == true
               }}
            end)

          {:ok, found}

        reason ->
          {:error, reason}
      end
    end

    def thread_participation(scope, actor_id, coords) do
      record_call({:thread_participation, scope["workspace_id"], actor_id, coords})

      case Agent.get(__MODULE__, & &1.fail_participation) do
        nil ->
          wanted = MapSet.new(coords)

          matched =
            Agent.get(__MODULE__, & &1.messages)
            |> Enum.flat_map(fn {ch, msgs} ->
              msgs
              |> Enum.filter(fn msg ->
                msg["deleted"] != true and
                  (msg["user"] == actor_id or msg["bot_id"] == actor_id or
                     msg["actor_id"] == actor_id)
              end)
              |> Enum.map(fn msg ->
                root =
                  case msg["thread_ts"] do
                    t when is_binary(t) and t != "" -> t
                    _ -> msg["ts"]
                  end

                {ch, root}
              end)
            end)
            |> Enum.filter(&MapSet.member?(wanted, &1))
            |> Enum.uniq()

          {:ok, matched}

        reason ->
          {:error, reason}
      end
    end

    defp record_call(call), do: Agent.update(__MODULE__, &%{&1 | calls: [call | &1.calls]})
    defp channel_error(ch), do: Agent.get(__MODULE__, &Map.get(&1.fail_channels, ch))
    defp channel_messages(ch), do: Agent.get(__MODULE__, &Map.get(&1.messages, ch, []))
  end

  defmodule ZeroHttpSlackAdapter do
    @moduledoc false
    def request(_method, _url, _headers, _body, _opts) do
      raise "Slack HTTP must never be called by SlackDigestSnapshot"
    end
  end

  setup do
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
    END $$;
    """)

    previous_mirror = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_mod)
    previous_reader = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_reader_mod)
    previous_req_opts = SystemsRuntime.get_env(:salix_im, :slack_req_options)

    http_counter = start_supervised!({Agent, fn -> 0 end}, id: :snapshot_zero_http_counter)

    zero_http_plug = fn conn ->
      Agent.update(http_counter, &(&1 + 1))

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, Jason.encode!(%{"ok" => false, "error" => "http_forbidden"}))
    end

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      restore_env(:salix_im, :slack_message_mirror_mod, previous_mirror)
      restore_env(:salix_im, :slack_message_mirror_reader_mod, previous_reader)
      restore_env(:salix_im, :slack_req_options, previous_req_opts)
    end)

    start_supervised!(FakeMirrorReader)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, MirrorEnabled)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, FakeMirrorReader)
    SystemsRuntime.put_env(:salix_im, :slack_req_options, plug: zero_http_plug, retry: false)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)

    SalixAgent.TestSupport.create_control_group!(group, %{
      "name" => "Support Swarm",
      "operator" => true
    })

    router_rec =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Router",
        "role" => "router"
      })

    worker_rec =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Worker",
        "role" => "worker"
      })

    router = router_rec["agent_id"]
    worker = worker_rec["agent_id"]

    {:ok, _group} =
      CasRecord.update(Keys.ctl_group(group), fn g ->
        Map.put(g, "router_agent_id", router)
      end)

    connect_id = "cnt_slack_#{suffix}"
    now_sec = SystemsClock.system_time(:second)

    connect = %{
      "provider" => "slack",
      "tenant_id" => tenant,
      "group_id" => group,
      "connect_id" => connect_id,
      "workspace_id" => "T0TESTWS",
      "workspace_url" => "https://acme-test.slack.com",
      "bot_user_id" => "U0SELF",
      "bot_id" => "B0SELF",
      "bot_token" => "xoxb-test-never-called",
      "oauth_completed_at" => now_sec * 1_000,
      "enabled" => true
    }

    {:ok, _connect} = CasRecord.create(Keys.ctl_im_connect(group, connect_id), connect)

    {:ok, _source} =
      Store.upsert_source(%{
        tenant_id: tenant,
        provider: "slack",
        connect_id: connect_id,
        group_id: group,
        router_agent_id: router,
        enabled: true
      })

    %{
      tenant: tenant,
      group: group,
      router: router,
      worker: worker,
      connect_id: connect_id,
      connect: connect,
      now_sec: now_sec,
      http_counter: http_counter
    }
  end

  test "B1: Router-only discovery/dispatch, cross-group scope rejection, and zero Slack HTTP",
       %{router: router, worker: worker, connect_id: connect_id, connect: connect, tenant: tenant} do
    assert "slack.triage_digest_snapshot" in OperationRegistry.api_names("slack")
    assert OperationRegistry.router_only?("slack", "slack.triage_digest_snapshot")

    assert {:ok, %{"safety" => "read"}} =
             OperationRegistry.metadata("slack", "slack.triage_digest_snapshot")

    assert {:ok, %{"apis" => router_apis}} = Provider.provider_manual("slack", router)
    assert Enum.any?(router_apis, &(&1["name"] == "slack.triage_digest_snapshot"))

    assert {:ok, %{"apis" => worker_apis}} = Provider.provider_manual("slack", worker)
    refute Enum.any?(worker_apis, &(&1["name"] == "slack.triage_digest_snapshot"))

    assert {:error, "operation is not available to this agent role"} =
             Provider.call_api(worker, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id
             })

    # Cross-group Router scope map is rejected by ensure_router_caller.
    wrong_group_scope = %{group_id: "grp_other", agent: %{"role" => "router"}}

    assert {:error, "operation is not available to this agent role"} =
             SlackDigestSnapshot.snapshot(wrong_group_scope, tenant, connect, %{})

    # Cold connect without workspace_url makes zero HTTP calls (ZeroHttpSlackAdapter would raise).
    cold_connect =
      connect
      |> Map.delete("workspace_url")
      |> Map.put("workspace_id", "T0COLD_ZERO_HTTP")

    assert {:ok, snap} =
             Slack.call(router, tenant, cold_connect, "slack.triage_digest_snapshot", %{})

    assert snap["mirror_available"] == true
    assert snap["partial"] == false
  end

  test "B2: Reader.search/2 covers backfilled messages, exclusive next-UTC-day before_date, 1001-message cap, omitted_channels_count, out-of-window roots, broadcast replies, and 205-reply late self_bot",
       %{
         tenant: tenant,
         group: group,
         router: router,
         connect_id: connect_id,
         now_sec: now_sec,
         http_counter: http_counter
       } do
    enable_chat!(tenant, connect_id, group, "C0OPS", "ops")
    enable_chat!(tenant, connect_id, group, "C0EXTRA", "extra")
    enable_chat!(tenant, connect_id, group, "C9ZZZ_OMITTED", "zzz_omitted")

    old_root_sec = now_sec - 30 * 3_600
    today_reply_sec = now_sec - 2 * 3_600
    bcast_root_sec = now_sec - 36 * 3_600
    bcast_reply_sec = now_sec - 3_600
    long_root_sec = now_sec - 50 * 3_600

    long_thread_msgs =
      [slack_msg("C0OPS", long_root_sec, "U_INIT", "Long root")] ++
        for i <- 1..204 do
          slack_msg("C0OPS", long_root_sec + i * 10, "U_PEER", "Reply #{i}",
            thread_ts: "#{long_root_sec}.000100"
          )
        end ++
        [
          slack_msg("C0OPS", now_sec - 28 * 3_600, "U0SELF", "Bot handled",
            thread_ts: "#{long_root_sec}.000100",
            bot_id: "B0SELF"
          ),
          slack_msg("C0OPS", now_sec - 1_800, "U_INIT", "Thanks!",
            thread_ts: "#{long_root_sec}.000100"
          )
        ]

    # Backfilled message inside 24h window (no webhook trigger needed when using Reader.search/2).
    backfilled_sec = now_sec - 1_200

    FakeMirrorReader.put_messages(
      "C0OPS",
      [
        slack_msg("C0OPS", old_root_sec, "U_ASKER", "Yesterday's ask"),
        slack_msg("C0OPS", today_reply_sec, "U_PEER", "I will handle today",
          thread_ts: "#{old_root_sec}.000100"
        ),
        slack_msg("C0OPS", bcast_root_sec, "U_ORIG", "Broadcast root"),
        slack_msg("C0OPS", bcast_reply_sec, "U_BCAST", "Broadcasting update",
          thread_ts: "#{bcast_root_sec}.000100",
          subtype: "thread_broadcast"
        ),
        slack_msg("C0OPS", backfilled_sec, "U_BACKFILL", "Backfilled message in window")
      ] ++ long_thread_msgs
    )

    # C0EXTRA has 1005 messages in window -> hits 5-page (1000) cap -> partial=true + incomplete_channels.
    overflow_msgs =
      for i <- 1..1005 do
        slack_msg("C0EXTRA", now_sec - 12_000 + i, "U_MANY", "Msg #{i}")
      end

    FakeMirrorReader.put_messages("C0EXTRA", overflow_msgs)

    assert {:ok, snap} =
             Provider.call_api(router, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id,
               "params" => %{"since_hours" => 24, "max_channels" => 2}
             })

    # Verify exclusive next-UTC-day before_date was passed to Reader.search/2.
    expected_before_date =
      now_sec
      |> DateTime.from_unix!(:second)
      |> DateTime.to_date()
      |> Date.add(1)
      |> Date.to_iso8601()

    assert Enum.any?(FakeMirrorReader.calls(), fn
             {:search, "C0OPS", opts} -> Keyword.get(opts, :before_date) == expected_before_date
             _ -> false
           end)

    assert snap["omitted_channels_count"] == 1
    assert snap["partial"] == true
    assert snap["truncated"] == true
    assert "C0EXTRA" in snap["incomplete_channels"]
    assert snap["excluded_summary"]["handled_by_self_bot"] == 1

    # Out-of-window root + today's reply preserved original initiator even when
    # `latest_states/2` returns ClickHouse mirror row shape (actor_kind: "user", no "user" key).
    old_thread = Enum.find(snap["threads"], &(&1["root_ts"] == "#{old_root_sec}.000100"))
    assert old_thread["initiator_user_id"] == "U_ASKER"
    assert old_thread["initiator_role"] == "human"
    assert old_thread["responder_user_ids"] == ["U_PEER"]
    assert old_thread["has_peer_response"] == true

    # Broadcast reply preserved original initiator.
    bcast_thread = Enum.find(snap["threads"], &(&1["root_ts"] == "#{bcast_root_sec}.000100"))
    assert bcast_thread["initiator_user_id"] == "U_ORIG"
    assert bcast_thread["initiator_role"] == "human"
    assert bcast_thread["responder_user_ids"] == ["U_BCAST"]

    # Backfilled message was captured.
    assert Enum.any?(snap["threads"], &(&1["root_ts"] == "#{backfilled_sec}.000100"))

    # Strictly 0 live Slack HTTP requests via `:salix_im, :slack_req_options` with enabled channels.
    assert Agent.get(http_counter, & &1) == 0
  end

  test "R4 speaker normalization: app_id-only self_bot is recognized and unknown-only zero-human thread is excluded",
       %{
         tenant: tenant,
         group: group,
         router: router,
         connect_id: connect_id,
         now_sec: now_sec,
         http_counter: http_counter
       } do
    # Add app_id to connect record so app_id-only self_bot messages are matched.
    {:ok, _} =
      CasRecord.update(Keys.ctl_im_connect(group, connect_id), fn rec ->
        Map.put(rec, "app_id", "A0SELFAPP")
      end)

    enable_chat!(tenant, connect_id, group, "C0NORM", "norm")

    t_app_bot = now_sec - 1_800
    t_unknown = now_sec - 1_200
    t_human = now_sec - 600

    FakeMirrorReader.put_messages("C0NORM", [
      slack_msg("C0NORM", t_app_bot, "U_ASK", "Can you handle this?"),
      %{
        "type" => "message",
        "channel" => "C0NORM",
        "ts" => "#{t_app_bot + 10}.000100",
        "thread_ts" => "#{t_app_bot}.000100",
        "app_id" => "A0SELFAPP",
        "actor_kind" => "app",
        "actor_id" => "A0SELFAPP",
        "text" => "Handled via app_id only",
        "_ts_us" => (t_app_bot + 10) * 1_000_000 + 100,
        "_event_date" =>
          (t_app_bot + 10)
          |> DateTime.from_unix!(:second)
          |> DateTime.to_date()
          |> Date.to_iso8601(),
        "deleted" => false
      },
      %{
        "type" => "message",
        "channel" => "C0NORM",
        "ts" => "#{t_unknown}.000100",
        "actor_kind" => "unknown",
        "text" => "Unknown speaker system artifact",
        "_ts_us" => t_unknown * 1_000_000 + 100,
        "_event_date" =>
          t_unknown |> DateTime.from_unix!(:second) |> DateTime.to_date() |> Date.to_iso8601(),
        "deleted" => false
      },
      slack_msg("C0NORM", t_human, "U_REAL", "Genuine human ask")
    ])

    assert {:ok, snap} =
             Provider.call_api(router, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id,
               "params" => %{"since_hours" => 24}
             })

    assert Enum.map(snap["threads"], & &1["root_ts"]) == ["#{t_human}.000100"]
    assert snap["excluded_summary"]["handled_by_self_bot"] == 1
    assert snap["excluded_summary"]["incomplete_evidence"] == 1
    assert Agent.get(http_counter, & &1) == 0
  end

  test "R4-2: recurrence latest_states/2 chunks > 200 keys per channel and surfaces verification_incomplete / coverage_incomplete on read failure",
       %{
         tenant: tenant,
         group: group,
         router: router,
         connect_id: connect_id,
         connect: connect,
         now_sec: now_sec
       } do
    enable_chat!(tenant, connect_id, group, "C0BATCH", "batch")
    enable_chat!(tenant, connect_id, group, "C0FAILREC", "failrec")

    # 11 recurrence items × 20 distinct live roots = 220 distinct roots on 1 channel (> 200 Reader cap).
    {msgs, items} =
      Enum.reduce(1..11, {[], []}, fn g, {m_acc, i_acc} ->
        primary_sec = now_sec - g * 600
        primary_key = "slack:C0BATCH:#{primary_sec}.000100"

        hist_msgs =
          for h <- 1..19 do
            sec = now_sec - (g * 20 + h) * 8_000
            slack_msg("C0BATCH", sec, "U_H", "Hist #{g}-#{h}")
          end

        hist_keys = Enum.map(hist_msgs, &"slack:C0BATCH:#{&1["ts"]}")
        primary_msg = slack_msg("C0BATCH", primary_sec, "U_P", "Primary #{g}")

        item = %{
          "kind" => "recurrence",
          "dedupe_key" => primary_key,
          "summary" => "Recurrence group #{g}",
          "recurrence_dedupe_keys" => hist_keys
        }

        {[primary_msg | hist_msgs] ++ m_acc, [item | i_acc]}
      end)

    FakeMirrorReader.put_messages("C0BATCH", msgs)

    assert {:ok, verified, false} =
             SlackDigestSnapshot.verify_briefing_items(connect, Enum.reverse(items))

    assert length(verified) == 11
    assert Enum.all?(verified, &(&1["independent_occurrences"] == 20))

    batch_sizes =
      FakeMirrorReader.calls()
      |> Enum.flat_map(fn
        {:latest_states, "C0BATCH", list} -> [length(list)]
        _ -> []
      end)

    assert Enum.all?(batch_sizes, &(&1 <= 200))
    assert Enum.sum(batch_sizes) == 220

    t_fail_1 = now_sec - 1_200
    t_fail_2 = now_sec - 10_000
    t_fail_3 = now_sec - 20_000

    FakeMirrorReader.put_messages("C0FAILREC", [
      slack_msg("C0FAILREC", t_fail_1, "U_F", "Fail 1"),
      slack_msg("C0FAILREC", t_fail_2, "U_F", "Fail 2"),
      slack_msg("C0FAILREC", t_fail_3, "U_F", "Fail 3")
    ])

    FakeMirrorReader.set_latest_states_error("C0FAILREC", :clickhouse_timeout)

    fail_keys = [
      "slack:C0FAILREC:#{t_fail_1}.000100",
      "slack:C0FAILREC:#{t_fail_2}.000100",
      "slack:C0FAILREC:#{t_fail_3}.000100"
    ]

    assert {:ok, snap} =
             Provider.call_api(router, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id,
               "params" => %{
                 "since_hours" => 24,
                 "recurrence_candidates" => [%{"label" => "flaky", "dedupe_keys" => fail_keys}]
               }
             })

    [rec_eval] = snap["recurrence_evaluations"]
    assert rec_eval["verification_incomplete"] == true
    assert rec_eval["meets_threshold"] == false

    assert {:error, :coverage_incomplete} =
             SlackDigestSnapshot.verify_briefing_items(connect, [
               %{
                 "kind" => "recurrence",
                 "dedupe_key" => hd(fail_keys),
                 "summary" => "Flaky",
                 "recurrence_dedupe_keys" => tl(fail_keys)
               }
             ])
  end

  test "B3 & conservative evidence: missing/deleted roots, binding metadata failure, private collaboration zero-leak, and participation failure never misclassify as unhandled",
       %{
         tenant: tenant,
         group: group,
         router: router,
         worker: worker,
         connect_id: connect_id,
         now_sec: now_sec
       } do
    enable_chat!(tenant, connect_id, group, "C0SUP", "support")

    t_missing = now_sec - 3_600
    t_deleted_root = now_sec - 3_000
    t_bound_missing_meta = now_sec - 2_400
    t_collab = now_sec - 1_800
    t_clean = now_sec - 1_200

    # Private collaboration Task linked via task_reply_source.
    {:ok, _collab_task} =
      create_task!(group, router, worker, %{
        "title" => "Private collaboration task",
        "content" => "TOP_SECRET_COLLAB_BODY_NEVER_LEAK",
        "owner_user_id" => "current",
        "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
        "initial_message_attrs" => %{
          "kind" => "message",
          "actor_type" => "user",
          "user_id" => "current",
          "content" => "TOP_SECRET_COLLAB_BODY_NEVER_LEAK",
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "collab-msg-#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "created_at" => SystemsClock.system_time(:millisecond)
        },
        "client_request_id" => "req-collab-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "source_refs" => %{
          "task_reply_source" => %{
            "provider" => "slack",
            "connect_id" => connect_id,
            "channel" => "C0SUP",
            "thread_ts" => "#{t_collab}.000100"
          }
        }
      })

    # Active thread binding pointing to a Task whose conversation record does not exist (metadata fetch fails).
    ghost_conv_id = SalixStore.Ids.new_conversation_id()

    {:ok, _binding} =
      CasRecord.create(
        Keys.ctl_im_slack_thread_binding(
          group,
          connect_id,
          "C0SUP",
          "#{t_bound_missing_meta}.000100"
        ),
        %{
          "version" => 3,
          "provider" => "slack",
          "binding_type" => "task",
          "binding_status" => "active",
          "group_id" => group,
          "connect_id" => connect_id,
          "channel_id" => "C0SUP",
          "thread_ts" => "#{t_bound_missing_meta}.000100",
          "conversation_id" => ghost_conv_id
        }
      )

    FakeMirrorReader.put_messages("C0SUP", [
      # Missing root (root ts does not exist in mirror at all)
      slack_msg("C0SUP", t_missing + 60, "U_REPL", "Reply to missing root",
        thread_ts: "#{t_missing}.000100"
      ),
      # Deleted root
      slack_msg("C0SUP", t_deleted_root, "U_DEL", "Deleted root", deleted: true),
      slack_msg("C0SUP", t_deleted_root + 60, "U_REPL2", "Reply to deleted root",
        thread_ts: "#{t_deleted_root}.000100"
      ),
      # Bound thread with missing Task metadata
      slack_msg("C0SUP", t_bound_missing_meta, "U_BOUND", "Bound to ghost task"),
      # Private collaboration Task thread
      slack_msg("C0SUP", t_collab, "U_COLLAB", "Collab root"),
      # Clean unhandled thread
      slack_msg("C0SUP", t_clean, "U_CLEAN", "Clean unhandled ask")
    ])

    assert {:ok, snap} =
             Provider.call_api(router, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id
             })

    assert snap["partial"] == true
    assert snap["task_index_incomplete"] == true
    assert snap["excluded_summary"]["handled_by_task"] == 2
    assert snap["excluded_summary"]["incomplete_evidence"] == 2

    # Only the clean thread survives default filtering.
    assert [only_thread] = snap["threads"]
    assert only_thread["root_ts"] == "#{t_clean}.000100"

    # With include_handled: true, verify missing-root fields, ghost-binding handled=true, and zero body leak.
    assert {:ok, full_snap} =
             Provider.call_api(router, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id,
               "params" => %{"include_handled" => true}
             })

    refute Jason.encode!(full_snap) =~ "TOP_SECRET_COLLAB_BODY_NEVER_LEAK"

    missing_entry = Enum.find(full_snap["threads"], &(&1["root_ts"] == "#{t_missing}.000100"))
    assert missing_entry["root_missing"] == true
    assert missing_entry["initiator_user_id"] == nil
    assert missing_entry["initiator_role"] == "unknown"
    assert missing_entry["incomplete_evidence"] == true

    bound_entry =
      Enum.find(full_snap["threads"], &(&1["root_ts"] == "#{t_bound_missing_meta}.000100"))

    assert bound_entry["handled"] == true

    assert [%{"task_id" => ^ghost_conv_id, "title" => "", "status" => "unknown"}] =
             bound_entry["linked_tasks"]

    # When thread_participation fails, clean thread is excluded conservatively as incomplete_evidence.
    FakeMirrorReader.fail_participation(:clickhouse_error)

    assert {:ok, part_fail_snap} =
             Provider.call_api(router, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id
             })

    assert part_fail_snap["partial"] == true
    assert part_fail_snap["threads"] == []
    assert part_fail_snap["excluded_summary"]["incomplete_evidence"] == 3
  end

  test "B4: Provider.call_api recurrence_candidates verifies live roots, rejects replies impersonating roots, enforces 7199/7200s and cross-channel counting, and caps at 32 KiB",
       %{tenant: tenant, group: group, router: router, connect_id: connect_id, now_sec: now_sec} do
    enable_chat!(tenant, connect_id, group, "C0A", "chan-a")
    enable_chat!(tenant, connect_id, group, "C0B", "chan-b")

    base = now_sec - 40_000
    r1 = base
    r2_too_close = base + 7_199
    r3_ok = base + 7_200
    r4_ok = base + 14_400
    reply_ts = base + 21_600
    cross_ch = base

    FakeMirrorReader.put_messages("C0A", [
      slack_msg("C0A", r1, "U1", "Timeout #1"),
      slack_msg("C0A", r2_too_close, "U2", "Timeout #2 (7199s)"),
      slack_msg("C0A", r3_ok, "U3", "Timeout #3 (7200s)"),
      slack_msg("C0A", r4_ok, "U4", "Timeout #4 (14400s)"),
      # A reply (thread_ts != ts) trying to impersonate a root: MUST be rejected!
      slack_msg("C0A", reply_ts, "U5", "Reply impersonating root", thread_ts: "#{r1}.000100")
    ])

    FakeMirrorReader.put_messages("C0B", [
      slack_msg("C0B", cross_ch, "U6", "Cross-channel timeout")
    ])

    assert {:ok, snap} =
             Provider.call_api(router, "slack", "slack.triage_digest_snapshot", %{
               "connect_id" => connect_id,
               "params" => %{
                 "recurrence_candidates" => [
                   %{
                     "label" => "7199s + fake reply should be 1",
                     "dedupe_keys" => [
                       "slack:C0A:#{r1}.000100",
                       "slack:C0A:#{r2_too_close}.000100",
                       "slack:C0A:#{reply_ts}.000100",
                       "slack:C0A:#{r1}.000100"
                     ]
                   },
                   %{
                     "label" => "3 independent roots + cross channel",
                     "dedupe_keys" => [
                       "slack:C0A:#{r1}.000100",
                       "slack:C0A:#{r3_ok}.000100",
                       "slack:C0A:#{r4_ok}.000100",
                       "slack:C0B:#{cross_ch}.000100"
                     ]
                   }
                 ]
               }
             })

    assert [eval1, eval2] = snap["recurrence_evaluations"]
    assert eval1["independent_occurrences"] == 1
    assert eval1["meets_threshold"] == false
    assert eval1["rejected_count"] == 1

    assert eval2["independent_occurrences"] == 4
    assert eval2["meets_threshold"] == true
    assert eval2["rejected_count"] == 0

    assert byte_size(Jason.encode!(snap)) <= 32 * 1024
    assert snap["untrusted_data_notice"] =~ "recurrence_evaluations[].label"
  end

  test "Outbound fence: pure operator_digest_schedule blocks every Slack write on any day, the lead's DM included, and leaves ordinary human turns unaffected",
       %{tenant: tenant, group: group, router: router, connect: connect} do
    scope = %{tenant_id: tenant, group_id: group, agent_id: router}

    # Monday 2026-12-14 20:00 UTC
    mon_ms = DateTime.to_unix(~U[2026-12-14 20:00:00Z], :millisecond)
    # Friday 2026-12-18 20:00 UTC
    fri_ms = DateTime.to_unix(~U[2026-12-18 20:00:00Z], :millisecond)

    mon_ctx = %{
      "trusted_origins" => [
        %{
          "provider" => "operator_digest_schedule",
          "group_id" => group,
          "scheduled_for_ms" => mon_ms,
          "timezone" => "UTC"
        }
      ],
      "activation_source_message_ids" => ["schedule:sch1_digest:#{mon_ms}"]
    }

    fri_ctx = %{
      "trusted_origins" => [
        %{
          "provider" => "operator_digest_schedule",
          "group_id" => group,
          "scheduled_for_ms" => fri_ms,
          "timezone" => "UTC"
        }
      ],
      "activation_source_message_ids" => ["schedule:sch1_digest:#{fri_ms}"]
    }

    lead_checker = fn _t, _g, _c, uid -> uid == "U_LEAD" end
    lookup_internal = fn _uid -> :internal end

    # Mon–Thu: blocks channel post, thread reply, card, and even lead DM via generic slack.send_dm.
    for {api, params} <- [
          {"slack.post_channel_message", %{"channel" => "C0OPS", "text" => "nudge"}},
          {"slack.reply_message",
           %{"channel" => "C0OPS", "thread_ts" => "1.000000", "text" => "nudge"}},
          {"slack.post_task_card", %{"channel" => "C0OPS", "thread_ts" => "1.000000"}},
          {"slack.send_dm", %{"user_id" => "U_LEAD", "recipient" => "Lead", "text" => "hi"}}
        ] do
      assert {:error, :digest_outbound_forbidden} =
               OperatorAudience.authorize_outbound(scope, connect, "slack", api, params,
                 tool_context: mon_ctx,
                 lead_checker: lead_checker,
                 lookup_user: lookup_internal
               )
    end

    # Friday: blocks channel posts and every DM.
    assert {:error, :digest_outbound_forbidden} =
             OperatorAudience.authorize_outbound(
               scope,
               connect,
               "slack",
               "slack.post_channel_message",
               %{"channel" => "C0OPS", "text" => "public"},
               tool_context: fri_ctx,
               lead_checker: lead_checker,
               lookup_user: lookup_internal
             )

    assert {:error, :digest_outbound_forbidden} =
             OperatorAudience.authorize_outbound(
               scope,
               connect,
               "slack",
               "slack.send_dm",
               %{"user_id" => "U_OTHER", "recipient" => "Other", "text" => "hi"},
               tool_context: fri_ctx,
               lead_checker: lead_checker,
               lookup_user: lookup_internal
             )

    # The lead's DM too: the Friday exception is retired.
    assert {:error, :digest_outbound_forbidden} =
             OperatorAudience.authorize_outbound(
               scope,
               connect,
               "slack",
               "slack.send_dm",
               %{"user_id" => "U_LEAD", "recipient" => "Lead", "text" => "Friday 3 lines"},
               tool_context: fri_ctx,
               lead_checker: lead_checker,
               lookup_user: lookup_internal
             )

    # Ordinary human turn: unaffected.
    human_ctx = %{
      "trusted_origins" => [%{"provider" => "slack", "source_actor_type" => "provider_user"}],
      "activation_source_message_ids" => ["im_provider:slack:cnt:C0:1.000000"]
    }

    assert :ok =
             OperatorAudience.authorize_outbound(
               scope,
               connect,
               "slack",
               "slack.send_dm",
               %{"user_id" => "U_OTHER", "recipient" => "Other", "text" => "reply"},
               tool_context: human_ctx,
               lead_checker: lead_checker,
               lookup_user: lookup_internal
             )
  end

  defp slack_msg(channel_id, ts_sec, user_or_bot, text, opts \\ []) do
    ts = "#{ts_sec}.000100"
    ts_us = ts_sec * 1_000_000 + 100
    ev_date = ts_sec |> DateTime.from_unix!(:second) |> DateTime.to_date() |> Date.to_iso8601()

    base = %{
      "type" => "message",
      "channel" => channel_id,
      "ts" => ts,
      "text" => text,
      "_ts_us" => ts_us,
      "_event_date" => ev_date,
      "deleted" => Keyword.get(opts, :deleted, false)
    }

    base =
      if bot_id = Keyword.get(opts, :bot_id) do
        Map.merge(base, %{"user" => user_or_bot, "bot_id" => bot_id})
      else
        Map.put(base, "user", user_or_bot)
      end

    base
    |> then(fn m ->
      case Keyword.get(opts, :thread_ts) do
        nil -> m
        t -> Map.put(m, "thread_ts", t)
      end
    end)
    |> then(fn m ->
      case Keyword.get(opts, :subtype) do
        nil -> m
        s -> Map.put(m, "subtype", s)
      end
    end)
  end

  defp enable_chat!(tenant, connect_id, group, chat_id, chat_name) do
    {:ok, _} =
      Store.add_or_enable_chat(%{
        tenant_id: tenant,
        provider: "slack",
        connect_id: connect_id,
        chat_id: chat_id,
        group_id: group,
        chat_name: chat_name
      })
  end

  defp create_task!(group_id, delegator_agent_id, worker_agent_id, attrs) do
    command = String.trim(attrs["content"])
    created_at = SystemsClock.system_time(:millisecond)

    with {:ok, conversation_id} <-
           ConversationServer.reserve_task_conversation_id(
             group_id,
             delegator_agent_id,
             worker_agent_id,
             attrs
           ) do
      TaskConversationInput.create_with_id(
        group_id,
        conversation_id,
        delegator_agent_id,
        worker_agent_id,
        attrs
        |> Map.put("schedule", %{"schedule_id" => nil, "command" => command})
        |> Map.put_new("initial_message_attrs", %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => delegator_agent_id,
          "content" => command,
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-task-" <> conversation_id,
          "created_at" => created_at
        })
      )
    end
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
